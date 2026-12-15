-- Mantiene la bandeja como un feed reciente. No elimina órdenes, facturas,
-- chats ni historiales: únicamente avisos de user_notifications.
create or replace function public.cleanup_my_notifications()
returns integer
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  removed_count integer := 0;
begin
  if auth.uid() is null then
    raise exception 'No autenticado';
  end if;

  with deleted as (
    delete from public.user_notifications
    where recipient_id = auth.uid()
      and created_at < now() - interval '30 days'
    returning 1
  )
  select count(*) into removed_count from deleted;

  with old_notifications as (
    select id
    from public.user_notifications
    where recipient_id = auth.uid()
    order by created_at desc
    offset 60
  ), deleted as (
    delete from public.user_notifications
    where id in (select id from old_notifications)
    returning 1
  )
  select removed_count + count(*) into removed_count from deleted;

  return removed_count;
end;
$$;

revoke all on function public.cleanup_my_notifications() from public;
grant execute on function public.cleanup_my_notifications() to authenticated;
