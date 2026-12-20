-- Sanewise security hardening: run once in Supabase Dashboard > SQL Editor.
-- Safe to re-run. This does not delete data and does not change normal use.
-- It stops a signed-in user from promoting themselves by editing their own
-- profile/page/group-member rows directly through the API.

-- 1) Protect privileged profile columns.
-- Only the service role (dashboard/SQL editor) or the founder admin account
-- may change is_admin, is_verified, verification_color or is_banned.
create or replace function public.protect_profile_privileges()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  jwt_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if auth.role() = 'service_role' or jwt_email = 'swissgunners@gmail.com' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.is_admin := false;
    new.is_verified := false;
    new.is_banned := false;
    new.verification_color := coalesce(nullif(new.verification_color, ''), 'pink');
  else
    new.is_admin := old.is_admin;
    new.is_verified := old.is_verified;
    new.verification_color := old.verification_color;
    new.is_banned := old.is_banned;
  end if;
  return new;
end;
$$;

drop trigger if exists protect_profile_privileges on public.profiles;
create trigger protect_profile_privileges
  before insert or update on public.profiles
  for each row execute function public.protect_profile_privileges();

-- 2) Protect official-page verification columns the same way.
create or replace function public.protect_page_privileges()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  jwt_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
begin
  if auth.role() = 'service_role' or jwt_email = 'swissgunners@gmail.com' then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.is_verified := false;
  else
    new.is_verified := old.is_verified;
    new.verification_color := old.verification_color;
  end if;
  return new;
end;
$$;

drop trigger if exists protect_page_privileges on public.pages;
create trigger protect_page_privileges
  before insert or update on public.pages
  for each row execute function public.protect_page_privileges();

-- 3) Stop group members promoting themselves to owner/admin.
-- Role changes are allowed only for the group owner, an existing group
-- admin, the founder admin account, or the service role. New members
-- always start as plain members unless added by owner/admin/founder.
create or replace function public.protect_group_member_role()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  jwt_email text := lower(coalesce(auth.jwt() ->> 'email', ''));
  actor uuid := auth.uid();
  actor_is_manager boolean := false;
begin
  if auth.role() = 'service_role' or jwt_email = 'swissgunners@gmail.com' then
    return new;
  end if;
  select exists (
    select 1 from public.groups g
    where g.id = new.group_id and g.owner_id = actor
  ) or exists (
    select 1 from public.group_members gm
    where gm.group_id = new.group_id and gm.user_id = actor
      and gm.role in ('owner', 'admin')
  ) into actor_is_manager;
  if actor_is_manager then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.role := 'member';
  else
    new.role := old.role;
    new.group_id := old.group_id;
    new.user_id := old.user_id;
  end if;
  return new;
end;
$$;

drop trigger if exists protect_group_member_role on public.group_members;
create trigger protect_group_member_role
  before insert or update on public.group_members
  for each row execute function public.protect_group_member_role();

-- 4) Make sure row level security is on for every Sanewise table.
-- (Enabling RLS does not create policies; existing policies stay as they are.
-- If any table below has no policy for a role, that role gets no access.)
alter table public.profiles enable row level security;
alter table public.posts enable row level security;
alter table public.comments enable row level security;
alter table public.likes enable row level security;
alter table public.friendships enable row level security;
alter table public.messages enable row level security;
alter table public.groups enable row level security;
alter table public.group_members enable row level security;
alter table public.group_messages enable row level security;
alter table public.group_posts enable row level security;
alter table public.stories enable row level security;
alter table public.story_views enable row level security;
alter table public.calls enable row level security;
alter table public.reports enable row level security;
alter table public.pages enable row level security;
alter table public.page_posts enable row level security;
alter table public.push_subscriptions enable row level security;
