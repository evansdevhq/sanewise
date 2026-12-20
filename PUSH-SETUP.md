# Sanewise Web Push setup

The website and service worker are ready. Closed-app delivery also needs a
sender server, because GitHub Pages only serves static files and cannot send
push messages or hold the private VAPID key. That sender is the Supabase
Edge Function in `supabase/functions/send-push/index.ts`.

## One-time Supabase setup (project owner)

1. Supabase Dashboard > SQL Editor: run `supabase/push-setup.sql`.
2. Edge Functions: create a function named `send-push` and paste
   `supabase/functions/send-push/index.ts`. Deploy it.
3. Edge Functions > Secrets: set `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`,
   `VAPID_SUBJECT` (`mailto:swissgunners@gmail.com`) and a long random
   `WEBHOOK_SECRET`. The private key is held by Evans outside this repo;
   never commit it to GitHub or put it in `index.html`.
4. Database > Webhooks: create INSERT webhooks for `messages`,
   `group_messages`, `calls` and `posts`, each posting to the `send-push`
   function URL with header `x-sanewise-webhook-secret` set to the same
   `WEBHOOK_SECRET` value.
5. On a phone: install Sanewise, sign in, open Notifications, tap
   "Turn on" and allow notifications. Status should read
   "On — this phone is registered".
6. Test with the app closed: send a message or call from another account.

## Phone limits

- Android Chrome: works installed or in browser after permission is allowed.
  Sound and vibration follow the phone notification settings; silent mode,
  Do Not Disturb and battery restrictions can still mute or delay alerts.
- iPhone/iPad: Web Push requires iOS/iPadOS 16.4 or later and Sanewise must
  be added to the Home Screen and opened from there before permission can be
  granted. It does not work from a Safari tab.
- No website can force a loud ring over silent mode, Do Not Disturb, or a
  muted notification channel. Calls use a persistent notification and a
  longer vibration pattern, within those operating system limits.
