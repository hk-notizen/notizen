'use strict';
/* Notizen Web 1.9.0 – Service Worker.
   Zweck: Die App startet auch ohne Verbindung (Flugmodus, Funkloch). Die Notizen selbst liegen weiter im
   Gerätespeicher der App (IndexedDB); hier wird nur die App-Seite selbst zwischengespeichert.
   - App-Seite (index.html): zuerst aus dem Netz (so kommt jede neue Version sofort an), die geladene Fassung wird
     gemerkt; ohne Netz (oder wenn das Netz 8 s nicht antwortet) die gemerkte Fassung.
   - Symbole, Manifest: gemerkte Fassung sofort, im Hintergrund aus dem Netz erneuert.
   - opencv.js (Scanner, 13 MB): beim ersten Gebrauch gemerkt, danach aus dem Speicher.
   - Alles andere (pCloud, kroeger-notizen.de, andere Adressen) geht unverändert ins Netz. */
const CACHE = 'notizen-app-v1';
const SHELL = ['./index.html', './manifest.webmanifest', './icon-180.png', './icon-512.png'];
const PAGE_TIMEOUT = 8000;

self.addEventListener('install', (e) => {
  e.waitUntil((async () => {
    const c = await caches.open(CACHE);
    // einzeln, damit ein fehlendes Symbol die Einrichtung nicht verhindert
    await Promise.all(SHELL.map((u) => fetch(u, { cache: 'no-store' }).then((r) => (r.ok ? c.put(u, r) : null)).catch(() => null)));
    await self.skipWaiting();
  })());
});

self.addEventListener('activate', (e) => {
  e.waitUntil((async () => {
    for (const k of await caches.keys()) if (k.startsWith('notizen-app-') && k !== CACHE) await caches.delete(k);
    await self.clients.claim();
  })());
});

const scopePath = () => new URL(self.registration.scope).pathname;
function isPage(req, url) {
  if (req.mode === 'navigate') return true;
  const p = url.pathname, s = scopePath();
  return p === s || p === s + 'index.html';
}

async function pageFirstNetwork(req) {
  const c = await caches.open(CACHE);
  const net = fetch(req, { cache: 'no-store' }).then(async (r) => {
    if (r && r.ok && r.type === 'basic') await c.put('./index.html', r.clone());
    return r;
  });
  try {
    return await Promise.race([net, new Promise((_, rej) => setTimeout(() => rej(new Error('Zeitlimit')), PAGE_TIMEOUT))]);
  } catch (err) {
    const hit = await c.match('./index.html');
    if (hit) { net.catch(() => {}); return hit; }
    return net; // nichts gemerkt: auf das Netz warten (oder dessen Fehler)
  }
}

async function staleWhileRevalidate(req, key) {
  const c = await caches.open(CACHE);
  const hit = await c.match(key);
  const net = fetch(req).then((r) => { if (r && r.ok && r.type === 'basic') c.put(key, r.clone()); return r; }).catch(() => null);
  if (hit) { net.catch(() => {}); return hit; }
  const r = await net;
  return r || new Response('', { status: 504, statusText: 'Offline' });
}

async function cacheFirst(req, key) {
  const c = await caches.open(CACHE);
  const hit = await c.match(key);
  if (hit) return hit;
  const r = await fetch(req);
  if (r && r.ok && r.type === 'basic') await c.put(key, r.clone());
  return r;
}

self.addEventListener('fetch', (e) => {
  const req = e.request;
  if (req.method !== 'GET') return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin || !url.pathname.startsWith(scopePath())) return;
  if (isPage(req, url)) { e.respondWith(pageFirstNetwork(req)); return; }
  const name = url.pathname.slice(scopePath().length);
  if (name === 'opencv.js') { e.respondWith(cacheFirst(req, './opencv.js')); return; }
  if (name === 'manifest.webmanifest' || /^icon-\d+\.png$/.test(name)) { e.respondWith(staleWhileRevalidate(req, './' + name)); return; }
  // sw.js selbst und alles Übrige: normal aus dem Netz
});
