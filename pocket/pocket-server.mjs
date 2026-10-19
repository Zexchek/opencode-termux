// pocket-server.mjs — мостик между телефонным браузером и сервером OpenCode.
//
//   • отдаёт собранный клиент из pocket/dist
//   • проксирует /api/* на OpenCode-сервер, подставляя Basic-авторизацию
//     (пароль живёт только здесь, в браузер не попадает)
//   • потоково передаёт SSE /api/event без буферизации
//
// Запуск:  node pocket-server.mjs
// Переменные: POCKET_PORT (4173), POCKET_HOST (127.0.0.1),
//             OPENCODE_PORT (4096), OPENCODE_HOST (127.0.0.1),
//             OPENCODE_SERVER_PASSWORD, OPENCODE_SERVER_USERNAME (opencode)

import http from "node:http"
import { createReadStream, existsSync, readFileSync, statSync } from "node:fs"
import { extname, join, resolve } from "node:path"
import { fileURLToPath } from "node:url"
import { homedir } from "node:os"

const HERE = fileURLToPath(new URL(".", import.meta.url))
const DIST = join(HERE, "dist")

// ── настройки ────────────────────────────────────────────────

function configFile() {
  for (const p of [join(homedir(), ".config", "opencode-pocket.json"), join(HERE, ".pocket.json")]) {
    try {
      if (existsSync(p)) return JSON.parse(readFileSync(p, "utf8"))
    } catch {
      // битый конфиг игнорируем
    }
  }
  return {}
}

const cfg = configFile()
const PORT = Number(process.env.POCKET_PORT ?? cfg.port ?? 4173)
const HOST = process.env.POCKET_HOST ?? cfg.host ?? "127.0.0.1"
const OC_HOST = process.env.OPENCODE_HOST ?? cfg.opencodeHost ?? "127.0.0.1"
const OC_PORT = Number(process.env.OPENCODE_PORT ?? cfg.opencodePort ?? 4096)
const OC_USER = process.env.OPENCODE_SERVER_USERNAME ?? cfg.username ?? "opencode"
const OC_PASS = process.env.OPENCODE_SERVER_PASSWORD ?? cfg.password ?? ""
const AUTH = OC_PASS ? "Basic " + Buffer.from(`${OC_USER}:${OC_PASS}`).toString("base64") : ""

// ── прокси ───────────────────────────────────────────────────

function proxy(req, res) {
  const headers = { ...req.headers, host: `${OC_HOST}:${OC_PORT}` }
  delete headers.connection
  delete headers["accept-encoding"] // SSE должен идти как есть, без сжатия
  if (AUTH) headers.authorization = AUTH

  const up = http.request(
    { host: OC_HOST, port: OC_PORT, method: req.method, path: req.url, headers },
    (upRes) => {
      res.writeHead(upRes.statusCode ?? 502, upRes.headers)
      upRes.pipe(res)
    },
  )

  up.on("error", (e) => {
    if (res.headersSent) {
      res.end()
      return
    }
    res.writeHead(502, { "content-type": "application/json; charset=utf-8" })
    res.end(
      JSON.stringify({
        error: "OpenCode-сервер недоступен",
        hint: `проверь, что он слушает ${OC_HOST}:${OC_PORT}`,
        detail: String(e.message),
      }),
    )
  })

  req.on("aborted", () => up.destroy())
  req.pipe(up)
}

// ── статика ──────────────────────────────────────────────────

const MIME = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".webmanifest": "application/manifest+json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".ico": "image/x-icon",
  ".woff2": "font/woff2",
  ".txt": "text/plain; charset=utf-8",
}

function sendFile(res, full, code = 200) {
  const type = MIME[extname(full).toLowerCase()] ?? "application/octet-stream"
  const immutable = /\.[0-9a-f]{8,}\.(js|css|woff2)$/.test(full)
  res.writeHead(code, {
    "content-type": type,
    "content-length": statSync(full).size,
    "cache-control": immutable ? "public, max-age=31536000, immutable" : "no-cache",
  })
  createReadStream(full).pipe(res)
}

function serveStatic(req, res) {
  const url = new URL(req.url ?? "/", "http://localhost")
  let path = decodeURIComponent(url.pathname)
  if (path === "/") path = "/index.html"

  const full = resolve(DIST, "." + path)
  if (full.startsWith(DIST) && existsSync(full) && statSync(full).isFile()) return sendFile(res, full)

  const index = join(DIST, "index.html")
  if (existsSync(index)) return sendFile(res, index, 200)

  res.writeHead(404, { "content-type": "text/plain; charset=utf-8" })
  res.end("клиент не собран: cd pocket && npm run build")
}

// ── сервер ───────────────────────────────────────────────────

const server = http.createServer((req, res) => {
  const path = (req.url ?? "/").split("?")[0]

  if (path === "/healthz") {
    res.writeHead(200, { "content-type": "application/json; charset=utf-8", "cache-control": "no-store" })
    res.end(
      JSON.stringify({
        pocket: "ok",
        opencode: `http://${OC_HOST}:${OC_PORT}`,
        password: AUTH ? "задан" : "не задан",
      }),
    )
    return
  }

  if (path === "/api" || path.startsWith("/api/")) return proxy(req, res)
  return serveStatic(req, res)
})

server.on("clientError", (_e, socket) => socket.destroy())

server.listen(PORT, HOST, () => {
  const built = existsSync(join(DIST, "index.html"))
  console.log("")
  console.log("  opencode pocket")
  console.log(`  клиент:   http://${HOST}:${PORT}${built ? "" : "   (не собран! cd pocket && npm run build)"}`)
  console.log(`  сервер:   http://${OC_HOST}:${OC_PORT}   пароль: ${AUTH ? "задан" : "не задан"}`)
  console.log("")
})
