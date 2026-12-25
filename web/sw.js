// Service worker webové verze (docs/web_app.md): aplikace se spustí i bez
// signálu (posilovna v suterénu). Soubory jedné verze jsou v jedné cache,
// takže se nikdy nemíchá starý kód s novým. BUILD_ID a CORE doplní
// tool/build_web.dart; změna obsahu = nová verze, která se stáhne na pozadí
// a převezme aplikaci, až se zavře a znovu otevře.
const BUILD_ID = '__BUILD_ID__';
const CORE = [/*__CORE__*/];
const CACHE = 'gymbar-app-' + BUILD_ID;
// Písma, která si Flutter stahuje z fonts.gstatic.com (stálé adresy).
const FONTS = 'gymbar-app-fonts';
const HOME = '/app';

self.addEventListener('install', (event) => {
  event.waitUntil(
    caches.open(CACHE).then((cache) => cache.addAll(
      [HOME, ...CORE].map((url) => new Request(url, { cache: 'no-cache' })))));
});

self.addEventListener('activate', (event) => {
  event.waitUntil(
    caches.keys().then((keys) => Promise.all(
      keys.filter((k) => k.startsWith('gymbar-app-') && k !== CACHE && k !== FONTS)
        .map((k) => caches.delete(k)))));
});

async function cacheFirst(cacheName, key, request) {
  const cache = await caches.open(cacheName);
  const hit = await cache.match(key);
  if (hit) return hit;
  const response = await fetch(request);
  if (response.ok && response.type !== 'opaque') {
    // Plné úložiště nesmí shodit načtení souboru.
    cache.put(key, response.clone()).catch(() => {});
  }
  return response;
}

self.addEventListener('fetch', (event) => {
  const request = event.request;
  if (request.method !== 'GET') return;
  const url = new URL(request.url);
  if (url.origin === self.location.origin) {
    if (url.pathname === HOME || url.pathname === HOME + '/') {
      event.respondWith(cacheFirst(CACHE, HOME, request));
    } else if (url.pathname.startsWith(HOME + '/')) {
      event.respondWith(cacheFirst(CACHE, url.pathname, request));
    }
  } else if (url.hostname === 'fonts.gstatic.com') {
    event.respondWith(cacheFirst(FONTS, request.url, request));
  }
});
