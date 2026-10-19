// Минимальный service worker.
// Нужен ровно для одного: без него Chrome не даёт «Установить приложение».
// Стратегия — сеть вперёд, кэш только как подстраховка. API никогда не кэшируем.

const CACHE = "opencode-pocket-v1"
const SHELL = ["/", "/manifest.webmanifest", "/icon.svg"]

self.addEventListener("install", (event) => {
  self.skipWaiting()
  event.waitUntil(caches.open(CACHE).then((c) => c.addAll(SHELL)))
})

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim()),
  )
})

self.addEventListener("fetch", (event) => {
  const req = event.request
  if (req.method !== "GET") return

  const url = new URL(req.url)
  if (url.origin !== self.location.origin) return
  if (url.pathname.startsWith("/api/")) return // стрим и данные — всегда живая сеть

  event.respondWith(
    fetch(req)
      .then((res) => {
        if (res.ok && !url.pathname.startsWith("/healthz")) {
          const copy = res.clone()
          caches.open(CACHE).then((c) => c.put(req, copy)).catch(() => {})
        }
        return res
      })
      .catch(() => caches.match(req).then((hit) => hit || caches.match("/"))),
  )
})
