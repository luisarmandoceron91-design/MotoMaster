-- Las solicitudes son para la recepción de la moto, no para prometer una
-- hora de reparación. El cupo se controla por franja y por día del taller.
drop index if exists public.appointments_one_active_mechanic_slot;

create or replace function private.reception_settings(
  target_hours jsonb
)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(target_hours -> 'reception', '{}'::jsonb);
$$;

create or replace function public.get_reception_availability(
  target_workshop_id uuid,
  target_date date
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  hours jsonb;
  settings jsonb;
  day_key text;
  day_schedule jsonb;
  blocked boolean := false;
  open_day boolean := false;
  morning_capacity integer;
  afternoon_capacity integer;
  morning_used integer;
  afternoon_used integer;
begin
  if not (private.is_active_workshop_client(target_workshop_id)
      or private.can_manage_service(target_workshop_id)) then
    raise exception 'No tienes acceso a este taller';
  end if;
  select opening_hours into hours from public.workshops where id = target_workshop_id;
  settings := private.reception_settings(coalesce(hours, '{}'::jsonb));
  day_key := case extract(isodow from target_date)
    when 1 then 'monday' when 2 then 'tuesday' when 3 then 'wednesday'
    when 4 then 'thursday' when 5 then 'friday' when 6 then 'saturday'
    else 'sunday' end;
  day_schedule := coalesce(hours -> day_key, '{}'::jsonb);
  blocked := coalesce(settings -> 'blockedDates', '[]'::jsonb) ? target_date::text;
  open_day := coalesce(day_schedule ->> 'closed', 'false') <> 'true' and not blocked;
  morning_capacity := greatest(0, coalesce((settings ->> 'morningCapacity')::integer, 3));
  afternoon_capacity := greatest(0, coalesce((settings ->> 'afternoonCapacity')::integer, 3));
  select count(*) filter (where (scheduled_at at time zone 'America/Bogota')::time < time '12:00'),
         count(*) filter (where (scheduled_at at time zone 'America/Bogota')::time >= time '12:00')
    into morning_used, afternoon_used
  from public.appointments
  where workshop_id = target_workshop_id
    and status in ('requested', 'confirmed', 'in_progress')
    and (scheduled_at at time zone 'America/Bogota')::date = target_date;
  return jsonb_build_object(
    'open', open_day,
    'morning_capacity', morning_capacity,
    'morning_used', morning_used,
    'afternoon_capacity', afternoon_capacity,
    'afternoon_used', afternoon_used,
    'morning_start', coalesce(settings ->> 'morningStart', '08:00'),
    'morning_end', coalesce(settings ->> 'morningEnd', '11:00'),
    'afternoon_start', coalesce(settings ->> 'afternoonStart', '13:00'),
    'afternoon_end', coalesce(settings ->> 'afternoonEnd', '16:00'),
    'message', case when blocked then 'El taller bloqueó esta fecha.'
                    when not open_day then 'El taller no recibe motos este día.'
                    else '' end
  );
end;
$$;

create or replace function private.enforce_reception_capacity()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_temp
as $$
declare
  availability jsonb;
  is_morning boolean;
  remaining integer;
begin
  -- Bloquea la fila del taller: dos clientes no pueden ocupar el último cupo
  -- al mismo tiempo desde dispositivos distintos.
  perform 1 from public.workshops where id = new.workshop_id for update;
  availability := public.get_reception_availability(
    new.workshop_id,
    (new.scheduled_at at time zone 'America/Bogota')::date
  );
  if coalesce((availability ->> 'open')::boolean, false) is not true then
    raise exception 'El taller no recibe motos en esta fecha';
  end if;
  is_morning := (new.scheduled_at at time zone 'America/Bogota')::time < time '12:00';
  remaining := case when is_morning
    then coalesce((availability ->> 'morning_capacity')::integer, 0) - coalesce((availability ->> 'morning_used')::integer, 0)
    else coalesce((availability ->> 'afternoon_capacity')::integer, 0) - coalesce((availability ->> 'afternoon_used')::integer, 0)
  end;
  if remaining <= 0 then
    raise exception 'No quedan cupos de recepción en esta franja';
  end if;
  return new;
end;
$$;

drop trigger if exists appointments_reception_capacity_guard on public.appointments;
create trigger appointments_reception_capacity_guard
before insert on public.appointments
for each row execute function private.enforce_reception_capacity();

revoke all on function public.get_reception_availability(uuid, date) from public;
grant execute on function public.get_reception_availability(uuid, date) to authenticated;
