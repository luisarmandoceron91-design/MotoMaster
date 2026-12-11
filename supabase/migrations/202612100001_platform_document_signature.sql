-- Firma configurable que se muestra al final de facturas y soportes.
insert into public.platform_settings (setting_key, setting_value)
values (
  'developer_document_signature',
  '{"enabled":true,"name":"luis armando ordoñez","title":"Arquitecto y desarrollador de la aplicación","contact":"luisarmandoceron91@gmail.com · 3207539325"}'::jsonb
)
on conflict (setting_key) do nothing;

create or replace function public.get_developer_document_signature()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select setting_value
  from public.platform_settings
  where setting_key = 'developer_document_signature';
$$;

create or replace function public.owner_update_developer_document_signature(
  new_enabled boolean,
  new_name text,
  new_title text,
  new_contact text
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_platform_owner() then
    raise exception 'Acceso exclusivo para el propietario de la plataforma';
  end if;
  if trim(new_name) = '' or trim(new_title) = '' or trim(new_contact) = '' then
    raise exception 'Completa los datos de la firma documental';
  end if;
  insert into public.platform_settings (
    setting_key, setting_value, updated_at, updated_by
  ) values (
    'developer_document_signature',
    jsonb_build_object(
      'enabled', coalesce(new_enabled, true),
      'name', trim(new_name),
      'title', trim(new_title),
      'contact', trim(new_contact)
    ), now(), auth.uid()
  ) on conflict (setting_key) do update set
    setting_value = excluded.setting_value,
    updated_at = excluded.updated_at,
    updated_by = excluded.updated_by;
end;
$$;

revoke all on function public.get_developer_document_signature() from public;
grant execute on function public.get_developer_document_signature() to anon, authenticated;
revoke all on function public.owner_update_developer_document_signature(boolean, text, text, text) from public, anon;
grant execute on function public.owner_update_developer_document_signature(boolean, text, text, text) to authenticated;

-- El historial de servicios se conserva por siete días. Después de ese plazo,
-- el personal autorizado del taller puede depurarlo desde su propia pantalla.
create or replace function public.delete_delivered_appointment(
  target_appointment_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  target_workshop_id uuid;
  target_stage text;
  delivered_at timestamptz;
begin
  select appointment.workshop_id,
         appointment.service_stage,
         coalesce(appointment.updated_at, appointment.scheduled_at)
    into target_workshop_id, target_stage, delivered_at
  from public.appointments appointment
  where appointment.id = target_appointment_id;

  if not found then
    raise exception 'No se encontró la entrega solicitada';
  end if;
  if not private.can_manage_service(target_workshop_id) then
    raise exception 'No tienes permiso para eliminar entregas de este taller';
  end if;
  if coalesce(target_stage, '') <> 'Entregada' then
    raise exception 'Solo se pueden eliminar servicios entregados';
  end if;
  if delivered_at > now() - interval '7 days' then
    raise exception 'La entrega se conserva protegida durante siete días';
  end if;

  delete from public.appointments where id = target_appointment_id;
end;
$$;

revoke all on function public.delete_delivered_appointment(uuid) from public, anon;
grant execute on function public.delete_delivered_appointment(uuid) to authenticated;
