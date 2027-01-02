// Sagar Garments app helper.
// Pages always come fresh from the internet (so prices and stock are never old);
// the saved copy is used only when the phone is offline. Shop data (Supabase) is never cached.
const VERSION = "sg-app-v59";
const SHELL = ["./", "index.html", "admin.html", "manifest.webmanifest", "admin.webmanifest", "admin-staff.html", "admin-staff.webmanifest", "store.css?v=20", "admin.css?v=31", "nav.js?v=1", "desk.js?v=1", "desk.css?v=2", "vendor/supabase-2.120.0.js",
  "icons/store-192.png", "icons/store-512.png", "icons/admin-192.png", "icons/admin-512.png"];

self.addEventListener("install", (e) => {
  e.waitUntil(caches.open(VERSION).then((c) => c.addAll(SHELL)).then(() => self.skipWaiting()));
});
self.addEventListener("activate", (e) => {
  e.waitUntil(caches.keys().then((keys) => Promise.all(keys.filter((k) => k !== VERSION).map((k) => caches.delete(k))))
    .then(() => self.clients.claim()));
});
self.addEventListener("fetch", (e) => {
  const req = e.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  if (url.origin !== self.location.origin) return; // Supabase, Razorpay, fonts: straight to the internet
  if (req.mode === "navigate") {
    e.respondWith(fetch(req).then((res) => {
      const copy = res.clone(); caches.open(VERSION).then((c) => c.put(req, copy)); return res;
    }).catch(() => caches.match(req, { ignoreSearch: true }).then((r) => r || caches.match(/\/admin[^/]*$/.test(url.pathname) ? "admin.html" : "index.html"))));
    return;
  }
  e.respondWith(caches.match(req).then((hit) => hit || fetch(req)));
});
