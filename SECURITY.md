# Sanewise security

## What protects Sanewise today

- Accounts use Supabase Auth with email confirmation. Passwords are hashed by
  Supabase and never stored in this repo or shown in the app.
- The website only contains the Supabase publishable key. That key is public
  by design; real protection comes from row level security (RLS) policies.
  The service-role key and the VAPID private key live only in Supabase
  Edge Function secrets, never in GitHub or the browser code.
- Private messages, group messages, calls, friendships, reports and push
  subscriptions return no rows to anonymous visitors (checked 20 Dec 2026).
- All user text is escaped before rendering, image/audio URLs are restricted
  to https or inline image data, and official-page links are https-only.
- A Content-Security-Policy limits scripts to this site plus the pinned
  Supabase library CDNs, and network calls to the Sanewise Supabase project.
  The main library script carries a Subresource Integrity hash.
- The Admin Dashboard opens only for the signed-in founder account
  (swissgunners@gmail.com), verified from the server session. A profile
  flag alone cannot open it.

## One-time owner steps (Supabase dashboard)

1. SQL Editor: run `supabase/security-hardening.sql`. This blocks users
   from promoting themselves to admin/verified, unbanning themselves,
   verifying their own page, or making themselves group owner/admin by
   editing rows through the API.
2. Authentication > Providers > Email: keep "Confirm email" on, set the
   minimum password length to at least 8, and turn on leaked-password
   protection if the plan allows it.
3. Authentication > Rate Limits: keep the default limits (do not raise).
4. Account security for the owner: turn on two-factor authentication (MFA)
   for the GitHub account, the Supabase account and the Gmail account.
   These three accounts control the whole app.
5. Rotate the VAPID key pair and WEBHOOK_SECRET, because the values were
   pasted through chat/browser records on 20 Dec 2026. Rotating VAPID
   means updating the public key in `index.html` and both secrets in
   Supabase, then users tap "Turn on" again for notifications.
6. Review RLS policies in Authentication > Policies: anonymous (anon)
   should ideally have no SELECT on profiles, posts, stories, comments,
   likes, story_views, group_posts and page_posts. The app only reads
   data after sign-in, so removing anon read access should not break it,
   but test sign-in, feed, groups and stories right after changing it.
   Private profiles and non-public pages were readable anonymously on
   20 Dec 2026, so this step matters for privacy.
7. Keep the GitHub App repository access limited to the repositories
   Muse needs, and never commit secrets, keystores or `.env` files.

## Honest limits

No website can be made impossible to hack. The goal is strong layers:
confirmed email, RLS, protected privilege columns, CSP, pinned library
code, MFA on owner accounts, and quick recovery (Supabase backups and
the ability to ban accounts and rotate keys).

## Auth email redirects (20 Dec 2026)

Sanewise and JBLINK share this Supabase project. Signup/resend in both apps
now pass an explicit `emailRedirectTo` (Sanewise:
`https://evansdevhq.github.io/sanewise/`, JBLINK:
`https://evansdevhq.github.io/jblink/`) instead of falling back to the
default `localhost:3000` Site URL. Dashboard → Authentication → URL
Configuration must still be set: Site URL
`https://evansdevhq.github.io/sanewise/`, Redirect URLs
`https://evansdevhq.github.io/sanewise/**` and
`https://evansdevhq.github.io/jblink/**`, localhost entries removed.
