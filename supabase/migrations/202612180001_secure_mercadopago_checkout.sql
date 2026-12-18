-- Checkout Pro real. Ningún cliente puede crear una orden pagada desde SQL:
-- la aprobación proviene únicamente de la API de Mercado Pago verificada por
-- la Edge Function de webhook.

alter table public.workshop_payment_accounts
  add column if not exists environment text not null default 'test'
    check (environment in ('test', 'production')),
  add column if not exists access_token_ciphertext text,
  add column if not exists refresh_token_ciphertext text,
  add column if not exists token_expires_at timestamptz,
  add column if not exists oauth_state_hash text,
  add column if not exists oauth_state_expires_at timestamptz,
  add column if not exists scopes text[] not null default '{}';

alter table public.orders
  add column if not exists external_reference text,
  add column if not exists idempotency_key uuid,
  add column if not exists stock_reserved boolean not null default false,
  add column if not exists confirmed_at timestamptz;

alter table public.payments
  add column if not exists preference_id text,
  add column if not exists payment_method_id text,
  add column if not exists payment_type_id text,
  add column if not exists status_detail text,
  add column if not exists webhook_verified_at timestamptz,
  add column if not exists last_provider_sync_at timestamptz;

create unique index if not exists orders_external_reference_unique
  on public.orders(external_reference) where external_reference is not null;
create unique index if not exists orders_client_idempotency_unique
  on public.orders(client_id, idempotency_key) where idempotency_key is not null;
create unique index if not exists payments_preference_unique
  on public.payments(preference_id) where preference_id is not null;

-- Crea una reserva y una orden pendiente. El precio, moneda y stock se leen
-- siempre de products en el servidor; el navegador nunca proporciona montos.
create or replace function public.prepare_mercadopago_order(
  p_product_id uuid,
  p_quantity integer,
  p_idempotency_key uuid
)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_user_id uuid := auth.uid();
  v_product public.products%rowtype;
  v_order public.orders%rowtype;
  v_existing_id uuid;
  v_reference text;
begin
  if v_user_id is null then
    raise exception 'Debes iniciar sesión para pagar.' using errcode = '28000';
  end if;
  if p_quantity is null or p_quantity < 1 then
    raise exception 'La cantidad no es válida.' using errcode = '22023';
  end if;
  if p_idempotency_key is null then
    raise exception 'Falta la clave de idempotencia.' using errcode = '22023';
  end if;

  select id into v_existing_id
  from public.orders
  where client_id = v_user_id and idempotency_key = p_idempotency_key
  limit 1;
  if v_existing_id is not null then
    select * into v_order from public.orders where id = v_existing_id;
    return jsonb_build_object(
      'order_id', v_order.id, 'workshop_id', v_order.workshop_id,
      'external_reference', v_order.external_reference,
      'amount', v_order.subtotal, 'currency', v_order.currency,
      'reused', true
    );
  end if;

  select * into v_product
  from public.products
  where id = p_product_id and is_active = true
  for update;
  if not found then
    raise exception 'El producto ya no está disponible.' using errcode = 'P0001';
  end if;
  if v_product.stock < p_quantity then
    raise exception 'No hay existencias suficientes.' using errcode = 'P0001';
  end if;
  if coalesce(v_product.currency, 'COP') <> 'COP' then
    raise exception 'Solo se permiten pagos en pesos colombianos.' using errcode = '22023';
  end if;

  v_reference := 'MM-' || replace(gen_random_uuid()::text, '-', '');
  insert into public.orders (
    workshop_id, client_id, status, currency, subtotal, platform_fee,
    payment_method, external_reference, idempotency_key, stock_reserved
  ) values (
    v_product.workshop_id, v_user_id, 'awaiting_payment', 'COP',
    v_product.price * p_quantity, 0, 'Mercado Pago', v_reference,
    p_idempotency_key, true
  ) returning * into v_order;

  insert into public.order_items (order_id, product_id, product_name, quantity, unit_price)
  values (v_order.id, v_product.id, v_product.name, p_quantity, v_product.price);
  insert into public.payments (order_id, provider, status, raw_status)
  values (v_order.id, 'mercado_pago', 'pending', 'created');

  update public.products set stock = stock - p_quantity, updated_at = now()
  where id = v_product.id;

  return jsonb_build_object(
    'order_id', v_order.id, 'workshop_id', v_order.workshop_id,
    'external_reference', v_reference, 'amount', v_order.subtotal,
    'currency', 'COP', 'product_id', v_product.id,
    'title', v_product.name, 'quantity', p_quantity, 'unit_price', v_product.price,
    'reused', false
  );
end;
$$;

-- Si no se puede abrir el Checkout se devuelve la reserva al inventario. Solo
-- el mismo cliente puede cancelar su orden pendiente.
create or replace function public.cancel_mercadopago_order(p_order_id uuid)
returns void
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_order public.orders%rowtype;
  v_item record;
begin
  select * into v_order from public.orders
  where id = p_order_id and client_id = auth.uid() for update;
  if not found then raise exception 'Orden no encontrada.' using errcode = 'P0001'; end if;
  if v_order.status <> 'awaiting_payment' then return; end if;
  if v_order.stock_reserved then
    for v_item in select product_id, quantity from public.order_items where order_id = v_order.id loop
      update public.products set stock = stock + v_item.quantity, updated_at = now()
      where id = v_item.product_id;
    end loop;
  end if;
  update public.orders set status = 'cancelled', stock_reserved = false, updated_at = now()
  where id = v_order.id;
  update public.payments set status = 'cancelled', raw_status = 'checkout_not_started', updated_at = now()
  where order_id = v_order.id;
end;
$$;

revoke all on function public.prepare_mercadopago_order(uuid, integer, uuid) from public;
revoke all on function public.cancel_mercadopago_order(uuid) from public;
grant execute on function public.prepare_mercadopago_order(uuid, integer, uuid) to authenticated;
grant execute on function public.cancel_mercadopago_order(uuid) to authenticated;

-- La función se ejecuta solamente usando service_role desde el webhook tras
-- consultar el pago directamente en Mercado Pago. No acepta datos del cliente.
create or replace function public.apply_mercadopago_payment(
  p_external_reference text,
  p_payment_id text,
  p_status text,
  p_status_detail text,
  p_payment_method_id text,
  p_payment_type_id text,
  p_preference_id text
)
returns uuid
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  v_order public.orders%rowtype;
  v_new_status text;
  v_item record;
  v_receipt text;
begin
  if current_user not in ('service_role', 'postgres') then
    raise exception 'Operación restringida.' using errcode = '42501';
  end if;
  select * into v_order from public.orders
  where external_reference = p_external_reference for update;
  if not found then raise exception 'Referencia no encontrada.' using errcode = 'P0001'; end if;

  v_new_status := case p_status
    when 'approved' then 'paid'
    when 'refunded' then 'refunded'
    when p_status in ('cancelled', 'canceled', 'rejected') then 'cancelled'
    else 'awaiting_payment'
  end;

  if v_new_status in ('cancelled', 'refunded') and v_order.stock_reserved then
    for v_item in select product_id, quantity from public.order_items where order_id = v_order.id loop
      update public.products set stock = stock + v_item.quantity, updated_at = now()
      where id = v_item.product_id;
    end loop;
    v_order.stock_reserved := false;
  end if;

  update public.orders set status = v_new_status, stock_reserved = v_order.stock_reserved,
    confirmed_at = case when v_new_status = 'paid' then coalesce(confirmed_at, now()) else confirmed_at end,
    updated_at = now()
  where id = v_order.id;
  update public.payments set provider_payment_id = p_payment_id, preference_id = coalesce(p_preference_id, preference_id),
    status = case p_status when 'approved' then 'approved' when 'refunded' then 'refunded'
      when p_status in ('cancelled', 'canceled') then 'cancelled' when 'rejected' then 'rejected' else 'pending' end,
    raw_status = p_status, status_detail = p_status_detail,
    payment_method_id = p_payment_method_id, payment_type_id = p_payment_type_id,
    approved_at = case when p_status = 'approved' then coalesce(approved_at, now()) else approved_at end,
    webhook_verified_at = now(), last_provider_sync_at = now(), updated_at = now()
  where order_id = v_order.id;

  if p_status = 'approved' then
    select receipt_number into v_receipt from public.receipts where order_id = v_order.id;
    if v_receipt is null then
      v_receipt := 'MP-' || to_char(now() at time zone 'America/Bogota', 'YYYY') || '-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 8));
      insert into public.receipts (order_id, receipt_number) values (v_order.id, v_receipt);
      insert into public.user_notifications (recipient_id, workshop_id, type, title, body, reference_id)
      values (v_order.client_id, v_order.workshop_id, 'purchase', 'Pago confirmado',
        'Tu pago fue confirmado. Recibo ' || v_receipt || '.', v_order.id);
      insert into public.user_notifications (recipient_id, workshop_id, type, title, body, reference_id)
      select wm.user_id, v_order.workshop_id, 'sale', 'Pago confirmado',
        'Una compra virtual fue aprobada.', v_order.id
      from public.workshop_members wm
      where wm.workshop_id = v_order.workshop_id and wm.status = 'active';
    end if;
  end if;
  return v_order.id;
end;
$$;
revoke all on function public.apply_mercadopago_payment(text, text, text, text, text, text, text) from public;
grant execute on function public.apply_mercadopago_payment(text, text, text, text, text, text, text) to service_role;
