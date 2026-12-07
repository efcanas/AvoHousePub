const CACHE_NAME = 'avohouse-images-v2';

self.addEventListener('install', event => {
  event.waitUntil(
    caches.open(CACHE_NAME).then(cache => {
      const scope = self.registration.scope;
      return cache.addAll([
        new URL('Fondo.webp', scope).href,
        new URL('LogoPrincipal.png', scope).href
      ]);
    }).then(() => self.skipWaiting())
  );
});

self.addEventListener('activate', event => {
  event.waitUntil(
    caches.keys().then(keys =>
      Promise.all(
        keys
          .filter(key => key.startsWith('avohouse-images-') && key !== CACHE_NAME)
          .map(key => caches.delete(key))
      )
    ).then(() => self.clients.claim())
  );
});


 // Web Push: avisos administrativos y confirmaciones de karaoke.
self.addEventListener('push', event => {
  let payload = {};
  try {
    payload = event.data ? event.data.json() : {};
  } catch (_) {
    payload = { body: event.data ? event.data.text() : '' };
  }

  const title = typeof payload.title === 'string' && payload.title
    ? payload.title
    : 'AvoHouse';
  const options = {
    body: typeof payload.body === 'string' ? payload.body : '',
    icon: payload.icon || new URL('LogoPrincipal.png', self.registration.scope).href,
    badge: payload.badge || new URL('LogoPrincipal.png', self.registration.scope).href,
    tag: payload.tag || 'ah-admin-notification',
    renotify: payload.renotify === true,
    requireInteraction: payload.requireInteraction === true,
    data: {
      url: typeof payload.url === 'string' ? payload.url : '/ahtv/admin/index.html',
      eventType: payload.eventType || '',
      expiresAt: payload.expiresAt || null
    }
  };

  if (payload.eventType === 'karaoke_authorized' && Number.isFinite(Date.parse(payload.expiresAt)) &&
      Date.parse(payload.expiresAt) <= Date.now()) {
    // The push service TTL may have elapsed between delivery and processing.
    // Web Push requires a visible notice; don't invite a late confirmation.
    options.body = 'El plazo de confirmación de esta solicitud ya terminó.';
  }
  event.waitUntil(self.registration.showNotification(title, options));
});

self.addEventListener('notificationclick', event => {
  event.notification.close();
  const relativeTarget = event.notification.data && event.notification.data.url
    ? event.notification.data.url
    : '/ahtv/admin/index.html';
  const targetUrl = new URL(relativeTarget, self.registration.scope).href;

  event.waitUntil((async () => {
    const windowClients = await self.clients.matchAll({
      type: 'window',
      includeUncontrolled: true
    });

    if (event.notification.data?.eventType === 'karaoke_authorized') {
      const target = new URL(targetUrl);
      if (target.origin !== self.location.origin || target.pathname !== '/ahtv/index.html') return;
      const existing = windowClients.find(client => {
        const url = new URL(client.url);
        return url.origin === target.origin && (url.pathname === '/ahtv/' || url.pathname === '/ahtv/index.html');
      });
      if (existing) {
        existing.postMessage({type:'AH_KARAOKE_OPEN'});
        return existing.focus();
      }
      if (self.clients.openWindow) return self.clients.openWindow(target.href);
      return;
    }

    for (const client of windowClients) {
      if ('focus' in client) {
        if ('navigate' in client) await client.navigate(targetUrl);
        return client.focus();
      }
    }
    if (self.clients.openWindow) return self.clients.openWindow(targetUrl);
  })());
});

self.addEventListener('fetch', event => {
  const request = event.request;
  const url = new URL(request.url);

  if (request.method !== 'GET' || url.origin !== self.location.origin || request.destination !== 'image') {
    return;
  }

  event.respondWith(
    caches.match(request).then(cached => {
      const network = fetch(request).then(response => {
        if (response.ok) {
          const copy = response.clone();
          caches.open(CACHE_NAME).then(cache => cache.put(request, copy));
        }
        return response;
      }).catch(() => cached);

      return cached || network;
    })
  );
});
