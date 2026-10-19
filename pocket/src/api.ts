// Тонкая обёртка над HTTP API OpenCode.
//
// Все запросы идут на тот же origin: их проксирует pocket-server.mjs,
// который подставляет пароль сервера. Браузер пароля не видит и не хранит.

export type ModelRef = { providerID: string; id: string }

export type SessionInfo = {
  id: string
  title?: string | null
  slug?: string | null
  parentID?: string | null
  location?: { directory?: string } | null
  time?: { created?: number; updated?: number } | null
}

export type Part = {
  type: string
  text?: string
  tool?: string
  state?: unknown
  [k: string]: unknown
}

export type Message = {
  id: string
  type: string
  content?: Part[] | null
  time?: { created?: number } | null
  [k: string]: unknown
}

export type ModelOption = { model: ModelRef; name: string; provider: string }

const H = { "content-type": "application/json" }

async function json<T>(r: Response): Promise<T> {
  if (!r.ok) throw new Error(`${r.status} ${(await r.text()).slice(0, 300)}`)
  return (await r.json()) as T
}

async function get<T>(url: string): Promise<T> {
  return json<T>(await fetch(url))
}

async function post<T>(url: string, body?: unknown): Promise<T> {
  return json<T>(
    await fetch(url, { method: "POST", headers: H, body: body === undefined ? undefined : JSON.stringify(body) }),
  )
}

export const oc = {
  async listSessions(): Promise<SessionInfo[]> {
    const r = await get<{ data?: SessionInfo[] }>("/api/session")
    return r.data ?? []
  },

  /** Создаёт сессию и (если указана папка) переносит её туда. */
  async createSession(input: { title?: string; model?: ModelRef | null; directory?: string }): Promise<SessionInfo> {
    const body: Record<string, unknown> = {}
    if (input.title) body.title = input.title
    if (input.model) body.model = input.model

    const r = await post<{ data?: SessionInfo }>("/api/session", body)
    const s = r.data
    if (!s?.id) throw new Error("сервер не вернул сессию")

    if (input.directory) {
      try {
        await oc.moveSession(s.id, input.directory)
      } catch (e) {
        // папки может не быть — сообщим, но сессию не потеряем
        throw new Error(`сессия создана, но папка не переключилась: ${String((e as Error).message ?? e)}`)
      }
    }
    return s
  },

  async moveSession(id: string, directory: string): Promise<void> {
    await post(`/api/session/${encodeURIComponent(id)}/move`, { directory })
  },

  async setModel(id: string, model: ModelRef): Promise<void> {
    await post(`/api/session/${encodeURIComponent(id)}/model`, { model })
  },

  async deleteSession(id: string): Promise<void> {
    const r = await fetch(`/api/session/${encodeURIComponent(id)}`, { method: "DELETE" })
    if (!r.ok && r.status !== 204) throw new Error(`delete: ${r.status}`)
  },

  async listMessages(id: string): Promise<Message[]> {
    const r = await get<{ data?: Message[] }>(`/api/session/${encodeURIComponent(id)}/message`)
    return r.data ?? []
  },

  async prompt(id: string, text: string): Promise<void> {
    await post(`/api/session/${encodeURIComponent(id)}/prompt`, { text, files: [] })
  },

  async abort(id: string): Promise<void> {
    try {
      await post(`/api/session/${encodeURIComponent(id)}/abort`, {})
    } catch {
      // у части версий эндпоинта нет — молчим
    }
  },

  /** Модели, доступные на сервере. Форма ответа у разных версий разная — разбираем терпимо. */
  async listModels(): Promise<ModelOption[]> {
    const raw = await get<Record<string, unknown>>("/api/model")
    const data = (raw?.data ?? raw) as unknown
    const out: ModelOption[] = []
    const seen = new Set<string>()

    const push = (m: Record<string, unknown> | null | undefined, providerID?: string) => {
      if (!m || typeof m !== "object") return
      const id = (m.id ?? m.modelID) as string | undefined
      const pid = (m.providerID ?? providerID ?? (m.provider as { id?: string } | undefined)?.id) as string | undefined
      if (!id || !pid) return
      const key = `${pid}/${id}`
      if (seen.has(key)) return
      seen.add(key)
      out.push({ model: { providerID: pid, id }, name: (m.name as string) ?? id, provider: pid })
    }

    if (Array.isArray(data)) {
      data.forEach((m) => push(m as Record<string, unknown>))
    } else if (data && typeof data === "object") {
      const d = data as Record<string, unknown>
      if (Array.isArray(d.models)) (d.models as Record<string, unknown>[]).forEach((m) => push(m))
      else if (Array.isArray(d.providers))
        (d.providers as Record<string, unknown>[]).forEach((p) =>
          ((p.models as Record<string, unknown>[]) ?? []).forEach((m) => push(m, p.id as string)),
        )
      else
        Object.entries(d).forEach(([pid, v]) => {
          const list = Array.isArray(v) ? v : ((v as { models?: unknown[] })?.models ?? [])
          if (Array.isArray(list)) (list as Record<string, unknown>[]).forEach((m) => push(m, pid))
        })
    }
    return out
  },
}

// Имена событий, которые сервер шлёт отдельным `event:`-полем.
// Если он шлёт только `data:` — сработает onmessage.
const EVENT_NAMES = [
  "server.connected",
  "session.created",
  "session.updated",
  "session.deleted",
  "session.inbox.enqueued",
  "session.inbox.delivered",
  "session.execution.started",
  "session.execution.succeeded",
  "session.execution.failed",
  "session.execution.cancelled",
  "session.step.started",
  "session.step.ended",
  "session.step.streamed",
  "session.text.started",
  "session.text.delta",
  "session.text.ended",
  "session.usage.updated",
  "session.permission.requested",
  "session.permission.replied",
] as const

export type OcEvent = { id?: string; type?: string; data?: Record<string, any>; [k: string]: unknown }

/** Подписка на поток событий. Возвращает функцию отписки. Переподключается сама. */
export function events(onEvent: (ev: OcEvent) => void): () => void {
  let es: EventSource | null = null
  let closed = false

  const handle = (raw: string) => {
    try {
      onEvent(JSON.parse(raw) as OcEvent)
    } catch {
      // мусорный кадр — пропускаем
    }
  }

  const open = () => {
    if (closed) return
    es = new EventSource("/api/event")
    es.onmessage = (m) => handle(m.data)
    for (const name of EVENT_NAMES) es.addEventListener(name, (m) => handle((m as MessageEvent).data))
    es.onerror = () => {
      es?.close()
      es = null
      if (!closed) setTimeout(open, 1500)
    }
  }

  open()
  return () => {
    closed = true
    es?.close()
    es = null
  }
}
