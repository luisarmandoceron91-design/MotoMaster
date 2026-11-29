-- Al confirmar el acceso permanente, el taller también debe quedar habilitado
-- para administradores y clientes. La validación AAL2 se conserva para que
-- solo la cuenta propietaria verificada pueda ejecutar esta acción.
create or replace function public.owner_set_workshop_access(
  target_workshop_id uuid,
  new_access_status text,
  change_reason text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_platform_owner() or not private.has_mfa() then
    raise exception 'Se requiere una sesion de propietario con verificacion en dos pasos';
  end if;
  if new_access_status not in ('trial', 'active', 'expired', 'suspended') then
    raise exception 'Estado de acceso no valido';
  end if;
  if length(trim(change_reason)) < 3 then
    raise exception 'El motivo es obligatorio';
  end if;

  update public.workshops
  set access_status = new_access_status,
      -- Confirmar pago permanente reactiva el taller, salvo que esté en la
      -- papelera; la recuperación de papelera debe seguir siendo explícita.
      status = case
        when new_access_status = 'active' and deleted_at is null then 'active'
        else status
      end,
      permanent_access = new_access_status = 'active',
      payment_status = case
        when new_access_status = 'active' then 'paid'
        else payment_status
      end,
      activated_at = case
        when new_access_status = 'active' then now()
        else activated_at
      end,
      suspended_at = case
        when new_access_status = 'suspended' then now()
        when new_access_status = 'active' then null
        else suspended_at
      end,
      access_note = trim(change_reason),
      updated_at = now()
  where id = target_workshop_id;

  if not found then
    raise exception 'Taller no encontrado';
  end if;

  insert into public.platform_audit_log (
    actor_id, action, entity_type, entity_id, detail
  ) values (
    (select auth.uid()),
    'workshop_access_changed',
    'workshop',
    target_workshop_id,
    jsonb_build_object(
      'access_status', new_access_status,
      'status', case when new_access_status = 'active' then 'active' else null end,
      'reason', trim(change_reason)
    )
  );
end;
$$;

revoke all on function public.owner_set_workshop_access(uuid, text, text)
from public, anon;
grant execute on function public.owner_set_workshop_access(uuid, text, text)
to authenticated;
