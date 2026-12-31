-- Sanewise Firebase (FCM) device tokens.
-- Run ONCE in Supabase Dashboard > SQL Editor, Sanewise project.
-- Idempotent / safe to re-run. Pattern follows JBLINK
-- (~/workspace/jblink-admin/supabase/device-tokens.sql) and the existing
-- Sanewise web-push table (~/workspace/sanewise-push/supabase/push-setup.sql).
--
-- This table is for NATIVE Android FCM tokens (package com.sane.sanewise).
-- It does NOT replace public.push_subscriptions (Web Push / VAPID for the
-- PWA) — both run side by side; send-push fans out to both.
-- Tokens are private: a signed-in user manages only their own rows,
-- Sanewise admins (profiles.is_admin) may read for support/diagnostics,
-- and the send-push Edge Function (service role, bypasses RLS) reads
-- across users to send and deletes dead tokens.

create table if not exists public.device_tokens (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null references auth.users(id) on delete cascade,
  token      text not null unique,
  platform   text not null default 'android'
             check (platform in ('android', 'ios', 'web')),
  app        text not null default 'sanewise'
             check (app in ('sanewise')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create index if not exists device_tokens_user_id_idx
  on public.device_tokens (user_id);
create index if not exists device_tokens_updated_at_idx
  on public.device_tokens (updated_at);

-- Keep updated_at fresh on every token refresh (app upserts on token).
create or replace function public.device_tokens_touch_updated_at()
returns trigger language plpgsql as $$
begin
  new.updated_at = now();
  return new;
end $$;

drop trigger if exists device_tokens_touch on public.device_tokens;
create trigger device_tokens_touch
  before update on public.device_tokens
  for each row execute function public.device_tokens_touch_updated_at();

alter table public.device_tokens enable row level security;

-- Helper: is the caller a Sanewise admin? SECURITY DEFINER so the policy
-- can read profiles without recursing into profiles RLS.
-- NOTE (gate): confirm public.profiles has columns (id uuid, is_admin boolean)
-- before running — is_admin is referenced by
-- ~/workspace/sanewise-push/supabase/security-hardening.sql. If the column
-- differs, adjust this function only; do not weaken the policies below.
create or replace function public.is_sanewise_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(
    (select p.is_admin from public.profiles p where p.id = auth.uid()),
    false
  );
$$;

-- Own rows: full manage. Admin: read-only across users.
-- No anon access at all (unlike JBLINK, Sanewise tokens are always tied
-- to a signed-in account — register only after login).
drop policy if exists "device tokens own select"   on public.device_tokens;
drop policy if exists "device tokens own insert"   on public.device_tokens;
drop policy if exists "device tokens own update"   on public.device_tokens;
drop policy if exists "device tokens own delete"   on public.device_tokens;
drop policy if exists "device tokens admin select" on public.device_tokens;

create policy "device tokens own select" on public.device_tokens
  for select to authenticated
  using (auth.uid() = user_id);

create policy "device tokens admin select" on public.device_tokens
  for select to authenticated
  using (public.is_sanewise_admin());

create policy "device tokens own insert" on public.device_tokens
  for insert to authenticated
  with check (auth.uid() = user_id);

create policy "device tokens own update" on public.device_tokens
  for update to authenticated
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);

create policy "device tokens own delete" on public.device_tokens
  for delete to authenticated
  using (auth.uid() = user_id);

-- App-side upsert (after login + notification permission granted):
--   supabase.from('device_tokens').upsert(
--     { user_id: user.id, token, platform: 'android' },
--     { onConflict: 'token' })
-- On logout: delete the row for this device's token.
-- On FCM onNewToken: upsert again (updated_at trigger stamps it).

-- Diagnostics (SQL editor / service role only):
--   select platform, count(*) from public.device_tokens group by 1;
--   select user_id, platform, updated_at from public.device_tokens
--    order by updated_at desc limit 20;
