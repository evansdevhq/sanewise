/* Sanewise service worker: offline shell + Web Push.
   Scope is confined to ./ by registration in index.html, so sibling
   sites on evansdevhq.github.io are never captured. */
const CACHE = 'sanewise-v46-2027-stable-friendly';
const SHELL = ['./', './index.html', './manifest.json', './icon.svg'];

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(SHELL)).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

self.addEventListener('fetch', (event) => {
  if (event.request.method !== 'GET') return;
  const url = new URL(event.request.url);
  if (url.origin !== self.location.origin) return; // never cache Supabase/API traffic
  const isShell = event.request.mode === 'navigate' ||
    SHELL.some((sh) => url.pathname.endsWith(sh.replace('./', '/')));
  if (!isShell) return;
  /* Network-first app shell with offline cache fallback. */
  event.respondWith(
    caches.open(CACHE).then(async (cache) => {
      const cached = await cache.match(event.request, { ignoreSearch: true }) ||
                     await cache.match('./index.html');
      const network = fetch(event.request, { cache: 'no-store' }).then((response) => {
        if (response && response.ok) { var isDoc = event.request.mode === 'navigate' || /\/(index\.html)?$/.test(url.pathname); cache.put(isDoc ? './index.html' : event.request, response.clone()); }
        return response;
      }).catch(() => null);
      /* Network-first for the app shell: a new Sanewise build replaces
         the old cached index on the next open instead of lingering in
         the Android WebView. Cache is only the offline fallback. */
      if (!cached) return network.then((r) => r || cache.match('./index.html'));
      const timeout = new Promise((res) => setTimeout(() => res(null), 700));
      return Promise.race([network, timeout]).then((r) => r || cached);
    })
  );
});

/* Closed-app alerts arrive here. The phone decides the actual sound:
   Web Push cannot override silent mode, Do Not Disturb, or volume. */
self.addEventListener('push', (event) => {
  let payload = {};
  try { payload = event.data ? event.data.json() : {}; }
  catch (e) { payload = { title: 'Sanewise', body: event.data ? event.data.text() : 'You have a new notification' }; }
  const isCall = payload.type === 'call';
  const title = payload.title || 'Sanewise';
  const options = {
    body: payload.body || 'You have a new notification',
    icon: payload.icon || 'icon.svg',
    badge: 'icon.svg',
    tag: payload.tag || ('sanewise-' + (payload.type || 'notice')),
    renotify: true,
    requireInteraction: isCall,
    vibrate: isCall ? [400, 150, 400, 150, 400] : [200, 100, 200],
    timestamp: payload.timestamp || Date.now(),
    data: {
      url: payload.url || './?view=notifications',
      view: payload.view || new URL(payload.url || './?view=notifications', self.registration.scope).searchParams.get('view') || 'notifications',
      with: payload.with || new URL(payload.url || './', self.registration.scope).searchParams.get('with') || '',
      group: payload.group || new URL(payload.url || './', self.registration.scope).searchParams.get('group') || '',
      type: payload.type || 'notice'
    }
  };
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', (event) => {
  event.notification.close();
  const data = event.notification.data || {};
  const target = new URL(data.url || './?view=notifications', self.registration.scope).href;
  event.waitUntil(
    self.clients.matchAll({ type: 'window', includeUncontrolled: true }).then((clients) => {
      for (const client of clients) {
        if (client.url.startsWith(self.registration.scope) && 'focus' in client) {
          client.postMessage({ type: 'sanewise-notification-click', search: new URL(target).search });
          if ('navigate' in client) client.navigate(target).catch(() => {});
          return client.focus();
        }
      }
      return self.clients.openWindow(target);
    })
  );
});

/* If the push service rotates a subscription, re-subscribe with the same
   key and ask any open page to save the new endpoint against the account. */
self.addEventListener('pushsubscriptionchange', (event) => {
  const key = event.oldSubscription && event.oldSubscription.options
    ? event.oldSubscription.options.applicationServerKey : null;
  event.waitUntil(
    self.registration.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: key })
      .then(() => self.clients.matchAll({ type: 'window', includeUncontrolled: true }))
      .then((clients) => clients.forEach((c) => c.postMessage({ type: 'sanewise-pushsubscriptionchange' })))
      .catch(() => {})
  );
});
