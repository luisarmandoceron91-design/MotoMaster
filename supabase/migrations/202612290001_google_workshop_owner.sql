-- Bind Google-linked workshop permissions to the verified creator.
create or replace function private.matches_workshop_login(target_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from auth.users u
    where u.id = auth.uid() and (
      not exists (select 1 from auth.identities i where i.user_id=u.id and i.provider='google')
      or (
        u.email_confirmed_at is not null
        and exists (select 1 from auth.identities i where i.user_id=u.id
          and i.provider='google' and lower(i.identity_data->>'email')=lower(u.email))
        and exists (select 1 from public.workshops w
          join public.workshop_members m on m.workshop_id=w.id
          where w.id=target_id and w.deleted_at is null and w.created_by=u.id
            and m.user_id=u.id and m.role='owner' and m.status='active')
      )
    )
  );
$$;
revoke all on function private.matches_workshop_login(uuid) from public, anon, authenticated;

create or replace function private.is_workshop_member(target_workshop_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.workshop_has_access(target_workshop_id) and exists (
    select 1 from public.workshop_members wm
    where wm.workshop_id = target_workshop_id
      and wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id) and wm.status = 'active'
  );
$$;

create or replace function private.is_workshop_owner(target_workshop_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.workshop_has_access(target_workshop_id) and exists (
    select 1 from public.workshop_members wm
    where wm.workshop_id = target_workshop_id
      and wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id) and wm.status = 'active'
      and wm.role = 'owner'
  );
$$;

create or replace function private.can_manage_workshop(target_workshop_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.workshop_has_access(target_workshop_id) and exists (
    select 1 from public.workshop_members wm
    where wm.workshop_id = target_workshop_id
      and wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id) and wm.status = 'active'
      and wm.role in ('owner', 'admin')
  );
$$;

create or replace function private.can_manage_service(target_workshop_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.workshop_has_access(target_workshop_id) and exists (
    select 1 from public.workshop_members wm
    where wm.workshop_id = target_workshop_id
      and wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id) and wm.status = 'active'
      and wm.role in ('owner', 'admin', 'receptionist', 'technician')
  );
$$;

create or replace function private.can_manage_inventory(target_workshop_id uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.workshop_has_access(target_workshop_id) and exists (
    select 1 from public.workshop_members wm
    where wm.workshop_id = target_workshop_id
      and wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id) and wm.status = 'active'
      and wm.role in ('owner', 'admin', 'inventory')
  );
$$;

create or replace function public.resolve_admin_access()
returns text
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then return null; end if;
  if private.is_platform_owner() then return 'platform_owner'; end if;

  if exists (
    select 1
    from public.workshop_members wm
    where wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id)
      and wm.status = 'active'
      and wm.role in ('owner', 'admin', 'receptionist', 'technician', 'inventory')
      and private.workshop_has_access(wm.workshop_id)
  ) then
    return 'workshop_staff';
  end if;

  if exists (
    select 1
    from public.workshop_members wm
    join public.workshops w on w.id = wm.workshop_id
    where wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id)
      and wm.status = 'active'
      and wm.role in ('owner', 'admin', 'receptionist', 'technician', 'inventory')
      and w.deleted_at is null
      and (w.status = 'suspended' or w.access_status = 'suspended')
  ) then
    return 'workshop_suspended';
  end if;

  if exists (
    select 1
    from public.workshop_members wm
    join public.workshops w on w.id = wm.workshop_id
    where wm.user_id = (select auth.uid())
      and private.matches_workshop_login(wm.workshop_id)
      and wm.status = 'active'
      and wm.role in ('owner', 'admin', 'receptionist', 'technician', 'inventory')
      and w.deleted_at is null
  ) then
    return 'workshop_expired';
  end if;

  return null;
end;
$$;
