-- ============================================================================
-- Sanewise RLS PRIVACY LOCK  (Supabase project: sanewise / ghgcrsjwpsywqwxfbhvx)
-- Evans approved 31 Dec 2026. Run ONCE in Supabase SQL Editor (idempotent:
-- safe to re-run). Whole file is one transaction: any error rolls back all.
--
-- Effect:
--   * anon (logged out, public key only): NO access to any app table.
--   * logged-in user: own + accepted friends' posts/comments/likes/stories;
--     page posts readable; messages/calls/friendships participants only;
--     private groups members only; reports/verification own + admin.
--   * profiles table: own + friends + pending-request counterpart +
--     group co-members + admin. Non-friend discovery ONLY via
--     sane_search_people(q) RPC returning id/username/full_name/is_verified.
--   * admin (swissgunners@gmail.com JWT email, or profiles.is_admin): full.
--
-- BEFORE RUNNING: deploy the app search change (see notes at bottom),
-- otherwise "find new people" search only finds existing friends, because
-- the app currently searches the locally loaded profiles list.
-- Feed/chat/groups/admin/Ask Sane/Earn need no app change: RLS filters the
-- app's broad select("*") queries server-side.
--
-- ROLLBACK (emergency, restores open access -- only if app breaks badly):
--   alter table public.<t> disable row level security;  -- per table below
--   grant all on all tables in schema public to anon, authenticated;
-- Then re-run this file once the cause is fixed. Do not leave rolled back.
-- ============================================================================

begin;

-- ---------- column guards ---------------------------------------------------
-- The app writes these columns with insert/update fallbacks, so some never
-- existed in the DB (first run failed: column gm.status does not exist).
-- Add every column the policies/helpers below reference that the app itself
-- writes or reads, so the lock cannot fail on a missing column again.
alter table public.group_members add column if not exists status text default 'accepted';
alter table public.group_members add column if not exists role text default 'member';
alter table public.group_members add column if not exists group_id uuid;
alter table public.group_members add column if not exists user_id uuid;
alter table public.profiles add column if not exists username text;
alter table public.profiles add column if not exists full_name text;
alter table public.profiles add column if not exists is_admin boolean default false;
alter table public.profiles add column if not exists is_verified boolean default false;
alter table public.profiles add column if not exists is_banned boolean default false;
alter table public.friendships add column if not exists requester_id uuid;
alter table public.friendships add column if not exists addressee_id uuid;
alter table public.friendships add column if not exists status text default 'pending';
alter table public.posts add column if not exists author_id uuid;
alter table public.posts add column if not exists page_id uuid;
alter table public.comments add column if not exists author_id uuid;
alter table public.comments add column if not exists post_id uuid;
alter table public.likes add column if not exists user_id uuid;
alter table public.likes add column if not exists post_id uuid;
alter table public.stories add column if not exists author_id uuid;
alter table public.story_views add column if not exists viewer_id uuid;
alter table public.story_views add column if not exists story_id uuid;
alter table public.messages add column if not exists sender_id uuid;
alter table public.messages add column if not exists receiver_id uuid;
alter table public.messages add column if not exists body text;
alter table public.calls add column if not exists caller_id uuid;
alter table public.calls add column if not exists receiver_id uuid;
alter table public.groups add column if not exists owner_id uuid;
alter table public.groups add column if not exists privacy text default 'public';
alter table public.group_posts add column if not exists group_id uuid;
alter table public.group_posts add column if not exists author_id uuid;
alter table public.group_messages add column if not exists group_id uuid;
alter table public.group_messages add column if not exists sender_id uuid;
alter table public.pages add column if not exists owner_id uuid;
alter table public.page_posts add column if not exists page_id uuid;
alter table public.page_posts add column if not exists author_id uuid;
alter table public.page_follows add column if not exists user_id uuid;
alter table public.reports add column if not exists reporter_id uuid;
alter table public.verification_requests add column if not exists user_id uuid;
alter table public.push_subscriptions add column if not exists user_id uuid;

-- ---------- helpers (security definer: bypass RLS, no policy recursion) ----
create or replace function public.sane_is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(lower(auth.jwt() ->> 'email') = 'swissgunners@gmail.com', false)
      or exists (select 1 from public.profiles p
                 where p.id = auth.uid() and coalesce(p.is_admin,false));
$$;

create or replace function public.sane_are_friends(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select a is not null and b is not null and exists (
    select 1 from public.friendships f
    where f.status = 'accepted'
      and ((f.requester_id = a and f.addressee_id = b)
        or (f.requester_id = b and f.addressee_id = a)));
$$;

create or replace function public.sane_group_member(gid uuid, uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select uid is not null and (
    exists (select 1 from public.group_members gm
            where gm.group_id = gid and gm.user_id = uid
              and coalesce(gm.status,'accepted') = 'accepted')
    or exists (select 1 from public.groups g
               where g.id = gid and g.owner_id = uid));
$$;

create or replace function public.sane_group_owner(gid uuid, uid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select uid is not null and exists (
    select 1 from public.groups g where g.id = gid and g.owner_id = uid);
$$;

-- A post is visible to its author, author's friends, admin, and everyone
-- logged in when it is a page post. Comments/likes may also hang off
-- page_posts rows, which are readable by any logged-in user.
create or replace function public.sane_can_see_post(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.sane_is_admin()
      or exists (select 1 from public.posts p where p.id = pid
                 and (p.author_id = auth.uid()
                      or p.page_id is not null
                      or public.sane_are_friends(auth.uid(), p.author_id)))
      or exists (select 1 from public.page_posts pp where pp.id = pid);
$$;

create or replace function public.sane_can_see_story(sid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.sane_is_admin()
      or exists (select 1 from public.stories s where s.id = sid
                 and (s.author_id = auth.uid()
                      or public.sane_are_friends(auth.uid(), s.author_id)));
$$;

-- Minimal non-friend discovery for search: name/username only, min 3 chars.
create or replace function public.sane_search_people(q text)
returns table (id uuid, username text, full_name text, is_verified boolean)
language sql stable security definer set search_path = public as $$
  select p.id, p.username, p.full_name, coalesce(p.is_verified,false)
  from public.profiles p
  where auth.uid() is not null
    and length(trim(coalesce(q,''))) >= 3
    and (p.username ilike '%' || replace(replace(trim(q),'%','\%'),'_','\_') || '%'
      or p.full_name ilike '%' || replace(replace(trim(q),'%','\%'),'_','\_') || '%')
  order by p.full_name nulls last
  limit 20;
$$;
revoke all on function public.sane_search_people(text) from public, anon;
grant execute on function public.sane_search_people(text) to authenticated;

-- ---------- drop every existing policy on app tables, enable RLS -----------
do $$
declare t text; pol record;
begin
  foreach t in array array[
    'profiles','posts','comments','likes','stories','story_views',
    'friendships','messages','calls','groups','group_members',
    'group_posts','group_messages','pages','page_posts','page_follows',
    'reports','verification_requests','push_subscriptions']
  loop
    if to_regclass('public.' || t) is null then
      raise notice 'skip missing table %', t; continue;
    end if;
    for pol in select policyname from pg_policies
               where schemaname = 'public' and tablename = t loop
      execute format('drop policy %I on public.%I', pol.policyname, t);
    end loop;
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

-- ---------- profiles --------------------------------------------------------
create policy sane_profiles_select on public.profiles for select to authenticated
using (public.sane_is_admin() or id = auth.uid()
       or public.sane_are_friends(auth.uid(), id)
       or exists (select 1 from public.friendships f          -- pending counterpart
                  where f.status = 'pending'
                    and ((f.requester_id = auth.uid() and f.addressee_id = profiles.id)
                      or (f.addressee_id = auth.uid() and f.requester_id = profiles.id)))
       or exists (select 1 from public.group_members a        -- group co-member
                  join public.group_members b on b.group_id = a.group_id
                  where a.user_id = auth.uid() and b.user_id = profiles.id
                    and coalesce(a.status,'accepted') = 'accepted'
                    and coalesce(b.status,'accepted') = 'accepted'));
create policy sane_profiles_insert on public.profiles for insert to authenticated
with check (id = auth.uid());
create policy sane_profiles_update on public.profiles for update to authenticated
using (id = auth.uid() or public.sane_is_admin())
with check (id = auth.uid() or public.sane_is_admin());
create policy sane_profiles_delete on public.profiles for delete to authenticated
using (id = auth.uid() or public.sane_is_admin());

-- stop self-promotion via profile update (is_admin/is_verified/is_banned)
create or replace function public.sane_guard_profile() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.sane_is_admin() then
    new.is_admin := old.is_admin;
    new.is_verified := old.is_verified;
    new.is_banned := old.is_banned;
  end if;
  return new;
end $$;
drop trigger if exists sane_guard_profile_trg on public.profiles;
create trigger sane_guard_profile_trg before update on public.profiles
for each row execute function public.sane_guard_profile();

-- ---------- posts / comments / likes / stories ------------------------------
create policy sane_posts_select on public.posts for select to authenticated
using (public.sane_is_admin() or author_id = auth.uid() or page_id is not null
       or public.sane_are_friends(auth.uid(), author_id));
create policy sane_posts_insert on public.posts for insert to authenticated
with check (author_id = auth.uid());
create policy sane_posts_update on public.posts for update to authenticated
using (author_id = auth.uid() or public.sane_is_admin())
with check (author_id = auth.uid() or public.sane_is_admin());
create policy sane_posts_delete on public.posts for delete to authenticated
using (author_id = auth.uid() or public.sane_is_admin());

create policy sane_comments_select on public.comments for select to authenticated
using (author_id = auth.uid() or public.sane_can_see_post(post_id));
create policy sane_comments_insert on public.comments for insert to authenticated
with check (author_id = auth.uid() and public.sane_can_see_post(post_id));
create policy sane_comments_update on public.comments for update to authenticated
using (author_id = auth.uid() or public.sane_is_admin())
with check (author_id = auth.uid() or public.sane_is_admin());
create policy sane_comments_delete on public.comments for delete to authenticated
using (author_id = auth.uid() or public.sane_is_admin());

create policy sane_likes_select on public.likes for select to authenticated
using (user_id = auth.uid() or public.sane_can_see_post(post_id));
create policy sane_likes_insert on public.likes for insert to authenticated
with check (user_id = auth.uid() and public.sane_can_see_post(post_id));
create policy sane_likes_update on public.likes for update to authenticated
using (user_id = auth.uid()) with check (user_id = auth.uid());
create policy sane_likes_delete on public.likes for delete to authenticated
using (user_id = auth.uid() or public.sane_is_admin());

create policy sane_stories_select on public.stories for select to authenticated
using (public.sane_is_admin() or author_id = auth.uid()
       or public.sane_are_friends(auth.uid(), author_id));
create policy sane_stories_insert on public.stories for insert to authenticated
with check (author_id = auth.uid());
create policy sane_stories_update on public.stories for update to authenticated
using (author_id = auth.uid() or public.sane_is_admin())
with check (author_id = auth.uid() or public.sane_is_admin());
create policy sane_stories_delete on public.stories for delete to authenticated
using (author_id = auth.uid() or public.sane_is_admin());

create policy sane_story_views_select on public.story_views for select to authenticated
using (viewer_id = auth.uid() or public.sane_is_admin()
       or exists (select 1 from public.stories s
                  where s.id = story_views.story_id and s.author_id = auth.uid()));
create policy sane_story_views_insert on public.story_views for insert to authenticated
with check (viewer_id = auth.uid() and public.sane_can_see_story(story_id));
create policy sane_story_views_delete on public.story_views for delete to authenticated
using (viewer_id = auth.uid() or public.sane_is_admin()
       or exists (select 1 from public.stories s
                  where s.id = story_views.story_id and s.author_id = auth.uid()));

-- ---------- friendships / messages / calls ----------------------------------
create policy sane_friendships_select on public.friendships for select to authenticated
using (public.sane_is_admin() or requester_id = auth.uid() or addressee_id = auth.uid());
create policy sane_friendships_insert on public.friendships for insert to authenticated
with check (requester_id = auth.uid());
create policy sane_friendships_update on public.friendships for update to authenticated
using (addressee_id = auth.uid() or public.sane_is_admin())
with check (addressee_id = auth.uid() or public.sane_is_admin());
create policy sane_friendships_delete on public.friendships for delete to authenticated
using (public.sane_is_admin() or requester_id = auth.uid() or addressee_id = auth.uid());

-- insert: friends/admin, plus group join-request markers to a group owner
create policy sane_messages_select on public.messages for select to authenticated
using (public.sane_is_admin() or sender_id = auth.uid() or receiver_id = auth.uid());
create policy sane_messages_insert on public.messages for insert to authenticated
with check (sender_id = auth.uid()
            and (public.sane_is_admin()
                 or public.sane_are_friends(auth.uid(), receiver_id)
                 or body like '\_\_SANE\_GROUP\_%' escape '\'));
create policy sane_messages_update on public.messages for update to authenticated
using (public.sane_is_admin() or sender_id = auth.uid() or receiver_id = auth.uid())
with check (public.sane_is_admin() or sender_id = auth.uid() or receiver_id = auth.uid());
create policy sane_messages_delete on public.messages for delete to authenticated
using (public.sane_is_admin() or sender_id = auth.uid() or receiver_id = auth.uid());

create policy sane_calls_select on public.calls for select to authenticated
using (public.sane_is_admin() or caller_id = auth.uid() or receiver_id = auth.uid());
create policy sane_calls_insert on public.calls for insert to authenticated
with check (caller_id = auth.uid()
            and (public.sane_is_admin() or public.sane_are_friends(auth.uid(), receiver_id)));
create policy sane_calls_update on public.calls for update to authenticated
using (public.sane_is_admin() or caller_id = auth.uid() or receiver_id = auth.uid())
with check (public.sane_is_admin() or caller_id = auth.uid() or receiver_id = auth.uid());
create policy sane_calls_delete on public.calls for delete to authenticated
using (public.sane_is_admin() or caller_id = auth.uid() or receiver_id = auth.uid());

-- ---------- groups ----------------------------------------------------------
create policy sane_groups_select on public.groups for select to authenticated
using (public.sane_is_admin() or owner_id = auth.uid()
       or coalesce(privacy,'public') <> 'private'
       or public.sane_group_member(id, auth.uid()));
create policy sane_groups_insert on public.groups for insert to authenticated
with check (owner_id = auth.uid());
create policy sane_groups_update on public.groups for update to authenticated
using (owner_id = auth.uid() or public.sane_is_admin())
with check (owner_id = auth.uid() or public.sane_is_admin());
create policy sane_groups_delete on public.groups for delete to authenticated
using (owner_id = auth.uid() or public.sane_is_admin());

create policy sane_group_members_select on public.group_members for select to authenticated
using (public.sane_is_admin() or user_id = auth.uid()
       or public.sane_group_member(group_id, auth.uid())
       or exists (select 1 from public.groups g where g.id = group_members.group_id
                  and coalesce(g.privacy,'public') <> 'private'));
create policy sane_group_members_insert on public.group_members for insert to authenticated
with check (user_id = auth.uid() or public.sane_is_admin()
            or public.sane_group_owner(group_id, auth.uid()));
create policy sane_group_members_update on public.group_members for update to authenticated
using (user_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()))
with check (user_id = auth.uid() or public.sane_is_admin()
            or public.sane_group_owner(group_id, auth.uid()));
create policy sane_group_members_delete on public.group_members for delete to authenticated
using (user_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()));

-- stop members self-accepting / self-promoting role in a group
create or replace function public.sane_guard_group_member() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not (public.sane_is_admin() or public.sane_group_owner(old.group_id, auth.uid())) then
    new.role := old.role;
    new.status := old.status;
    new.group_id := old.group_id;
    new.user_id := old.user_id;
  end if;
  return new;
end $$;
drop trigger if exists sane_guard_group_member_trg on public.group_members;
create trigger sane_guard_group_member_trg before update on public.group_members
for each row execute function public.sane_guard_group_member();

create policy sane_group_posts_select on public.group_posts for select to authenticated
using (public.sane_is_admin() or public.sane_group_member(group_id, auth.uid()));
create policy sane_group_posts_insert on public.group_posts for insert to authenticated
with check (author_id = auth.uid() and public.sane_group_member(group_id, auth.uid()));
create policy sane_group_posts_update on public.group_posts for update to authenticated
using (author_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()))
with check (author_id = auth.uid() or public.sane_is_admin()
            or public.sane_group_owner(group_id, auth.uid()));
create policy sane_group_posts_delete on public.group_posts for delete to authenticated
using (author_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()));

create policy sane_group_messages_select on public.group_messages for select to authenticated
using (public.sane_is_admin() or public.sane_group_member(group_id, auth.uid()));
create policy sane_group_messages_insert on public.group_messages for insert to authenticated
with check (sender_id = auth.uid() and public.sane_group_member(group_id, auth.uid()));
create policy sane_group_messages_update on public.group_messages for update to authenticated
using (sender_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()))
with check (sender_id = auth.uid() or public.sane_is_admin()
            or public.sane_group_owner(group_id, auth.uid()));
create policy sane_group_messages_delete on public.group_messages for delete to authenticated
using (sender_id = auth.uid() or public.sane_is_admin()
       or public.sane_group_owner(group_id, auth.uid()));

-- ---------- pages -----------------------------------------------------------
create policy sane_pages_select on public.pages for select to authenticated using (true);
create policy sane_pages_insert on public.pages for insert to authenticated
with check (owner_id = auth.uid() or public.sane_is_admin());
create policy sane_pages_update on public.pages for update to authenticated
using (owner_id = auth.uid() or public.sane_is_admin())
with check (owner_id = auth.uid() or public.sane_is_admin());
create policy sane_pages_delete on public.pages for delete to authenticated
using (owner_id = auth.uid() or public.sane_is_admin());

create policy sane_page_posts_select on public.page_posts for select to authenticated using (true);
create policy sane_page_posts_insert on public.page_posts for insert to authenticated
with check (author_id = auth.uid());
create policy sane_page_posts_update on public.page_posts for update to authenticated
using (author_id = auth.uid() or public.sane_is_admin()
       or exists (select 1 from public.pages pg
                  where pg.id = page_posts.page_id and pg.owner_id = auth.uid()))
with check (author_id = auth.uid() or public.sane_is_admin()
            or exists (select 1 from public.pages pg
                       where pg.id = page_posts.page_id and pg.owner_id = auth.uid()));
create policy sane_page_posts_delete on public.page_posts for delete to authenticated
using (author_id = auth.uid() or public.sane_is_admin()
       or exists (select 1 from public.pages pg
                  where pg.id = page_posts.page_id and pg.owner_id = auth.uid()));

create policy sane_page_follows_select on public.page_follows for select to authenticated
using (user_id = auth.uid() or public.sane_is_admin());
create policy sane_page_follows_insert on public.page_follows for insert to authenticated
with check (user_id = auth.uid());
create policy sane_page_follows_delete on public.page_follows for delete to authenticated
using (user_id = auth.uid() or public.sane_is_admin());

-- ---------- reports / verification / push -----------------------------------
create policy sane_reports_select on public.reports for select to authenticated
using (reporter_id = auth.uid() or public.sane_is_admin());
create policy sane_reports_insert on public.reports for insert to authenticated
with check (reporter_id = auth.uid());
create policy sane_reports_update on public.reports for update to authenticated
using (public.sane_is_admin()) with check (public.sane_is_admin());
create policy sane_reports_delete on public.reports for delete to authenticated
using (public.sane_is_admin());

create policy sane_verification_select on public.verification_requests for select to authenticated
using (user_id = auth.uid() or public.sane_is_admin());
create policy sane_verification_insert on public.verification_requests for insert to authenticated
with check (user_id = auth.uid() or public.sane_is_admin());
create policy sane_verification_update on public.verification_requests for update to authenticated
using (user_id = auth.uid() or public.sane_is_admin())
with check (user_id = auth.uid() or public.sane_is_admin());
create policy sane_verification_delete on public.verification_requests for delete to authenticated
using (public.sane_is_admin());

create policy sane_push_select on public.push_subscriptions for select to authenticated
using (user_id = auth.uid() or public.sane_is_admin());
create policy sane_push_insert on public.push_subscriptions for insert to authenticated
with check (user_id = auth.uid());
create policy sane_push_update on public.push_subscriptions for update to authenticated
using (user_id = auth.uid() or public.sane_is_admin())
with check (user_id = auth.uid() or public.sane_is_admin());
create policy sane_push_delete on public.push_subscriptions for delete to authenticated
using (user_id = auth.uid() or public.sane_is_admin());

commit;

-- ============================================================================
-- APP CHANGE NEEDED BEFORE RUNNING (search only):
-- App search is local over loaded profiles; after this lock that list holds
-- only own/friends/pending/co-members, so finding NEW people breaks.
-- On search input (>=3 chars) call:
--   sb.rpc("sane_search_people", {q: query})
-- and render rows as initials-only non-friend results with Add friend.
-- Everything else (feed, chat, groups, pages, admin, Ask Sane reports,
-- Earn) works unchanged; broad queries are filtered by RLS. Known cosmetic
-- effect: page follower counts / group member counts show only rows the
-- viewer may see.
--
-- VERIFY AFTER RUNNING (anon key only, no login) -- expect [] or 401/403:
--   GET {SUPABASE_URL}/rest/v1/profiles?select=id   (apikey + Bearer anon)
--   GET {SUPABASE_URL}/rest/v1/posts?select=id
--   GET {SUPABASE_URL}/rest/v1/comments?select=id
--   GET {SUPABASE_URL}/rest/v1/stories?select=id
--   GET {SUPABASE_URL}/rest/v1/likes?select=id
--   GET {SUPABASE_URL}/rest/v1/messages?select=id
--   POST {SUPABASE_URL}/rest/v1/rpc/sane_search_people {"q":"solomon"}
-- In SQL editor (runs as postgres, bypasses RLS -- only checks setup):
--   select tablename, rowsecurity from pg_tables
--    where schemaname='public' order by 1;
--   select tablename, count(*) from pg_policies
--    where schemaname='public' group by 1 order by 1;
-- Then phone-test as Evans + one normal user: login, feed, search new
-- person, friend request/accept, chat, group, page, Ask Sane, admin panel.
-- ============================================================================
