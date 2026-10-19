import { For, Show, createMemo, createSignal, onCleanup, onMount } from "solid-js"
import {
  events,
  oc,
  type Message,
  type ModelOption,
  type ModelRef,
  type Part,
  type SessionInfo,
} from "./api"

const DEFAULT_DIR = "/data/data/com.termux/files/home"

function relTime(ms?: number | null): string {
  if (!ms) return ""
  const diff = Date.now() - ms
  const min = Math.floor(diff / 60000)
  if (min < 1) return "сейчас"
  if (min < 60) return `${min} мин`
  const h = Math.floor(min / 60)
  if (h < 24) return `${h} ч`
  return `${Math.floor(h / 24)} д`
}

function shortDir(dir?: string | null): string {
  if (!dir) return ""
  return dir.replace("/data/data/com.termux/files/home", "~").replace(/\/+$/, "")
}

function partText(p: Part): string {
  if (typeof p.text === "string") return p.text
  if (typeof p.content === "string") return p.content
  return ""
}

/** Текстовые части сообщения, склеенные в один блок. */
function messageText(m: Message): string {
  const parts = m.content
  if (!Array.isArray(parts)) return ""
  return parts
    .filter((p) => p && p.type === "text")
    .map(partText)
    .join("")
    .trim()
}

function toolParts(m: Message): Part[] {
  const parts = m.content
  if (!Array.isArray(parts)) return []
  return parts.filter((p) => p && p.type !== "text")
}

function toolLabel(p: Part): string {
  const name = p.tool ?? p.type
  const state = p.state as { status?: string; input?: Record<string, unknown> } | undefined
  const status = state?.status ?? ""
  return status ? `${name} · ${status}` : String(name)
}

export function App() {
  const [sessions, setSessions] = createSignal<SessionInfo[]>([])
  const [view, setView] = createSignal<"list" | "chat">("list")
  const [current, setCurrent] = createSignal<string | null>(null)
  const [messages, setMessages] = createSignal<Message[]>([])
  const [live, setLive] = createSignal<{ id: string; text: string } | null>(null)
  const [busy, setBusy] = createSignal(false)
  const [input, setInput] = createSignal("")
  const [err, setErr] = createSignal<string | null>(null)
  const [connected, setConnected] = createSignal(false)
  const [models, setModels] = createSignal<ModelOption[]>([])
  const [model, setModel] = createSignal<ModelRef | null>(null)
  const [usage, setUsage] = createSignal<string | null>(null)
  const [newOpen, setNewOpen] = createSignal(false)
  const [newTitle, setNewTitle] = createSignal("")
  const [newDir, setNewDir] = createSignal(DEFAULT_DIR)
  const [pickedModel, setPickedModel] = createSignal<string>("")

  let scroller: HTMLDivElement | undefined
  let listRef: HTMLDivElement | undefined

  const currentSession = createMemo(() => sessions().find((s) => s.id === current()) ?? null)
  const modelLabel = createMemo(() => {
    const m = model()
    if (!m) return "модель по умолчанию"
    const f = models().find((x) => x.model.providerID === m.providerID && x.model.id === m.id)
    return f ? f.name : `${m.providerID}/${m.id}`
  })

  const scrollDown = () => {
    queueMicrotask(() => {
      if (scroller) scroller.scrollTop = scroller.scrollHeight
    })
  }

  async function refreshSessions() {
    try {
      setSessions(await oc.listSessions())
    } catch (e) {
      setErr(String((e as Error)?.message ?? e))
    }
  }

  async function openSession(id: string) {
    setCurrent(id)
    setView("chat")
    setMessages([])
    setLive(null)
    setUsage(null)
    setErr(null)
    try {
      setMessages(await oc.listMessages(id))
      scrollDown()
    } catch (e) {
      setErr(String((e as Error)?.message ?? e))
    }
  }

  async function reloadMessages() {
    const id = current()
    if (!id) return
    try {
      setMessages(await oc.listMessages(id))
      scrollDown()
    } catch {
      // тихо: следующее событие поправит
    }
  }

  async function send() {
    const text = input().trim()
    const id = current()
    if (!text || !id || busy()) return
    setInput("")
    setErr(null)
    setBusy(true)
    try {
      await oc.prompt(id, text)
    } catch (e) {
      setErr(String((e as Error)?.message ?? e))
      setBusy(false)
      return
    }
    await reloadMessages()
  }

  async function createNew() {
    const title = newTitle().trim() || undefined
    const dir = newDir().trim() || undefined
    const key = pickedModel()
    const chosen = key ? (models().find((m) => `${m.model.providerID}/${m.model.id}` === key)?.model ?? null) : model()

    setErr(null)
    try {
      const s = await oc.createSession({ title, model: chosen, directory: dir })
      setNewOpen(false)
      setNewTitle("")
      await refreshSessions()
      await openSession(s.id)
    } catch (e) {
      setErr(String((e as Error)?.message ?? e))
      await refreshSessions()
    }
  }

  async function removeSession(id: string) {
    try {
      await oc.deleteSession(id)
      if (current() === id) {
        setCurrent(null)
        setView("list")
      }
      await refreshSessions()
    } catch (e) {
      setErr(String((e as Error)?.message ?? e))
    }
  }

  onMount(async () => {
    await refreshSessions()
    try {
      const m = await oc.listModels()
      setModels(m)
      if (m.length) {
        setPickedModel(`${m[0].model.providerID}/${m[0].model.id}`)
      }
    } catch {
      // модели не критичны
    }

    const stop = events((ev) => {
      const type = ev.type ?? ""
      const d = (ev.data ?? {}) as Record<string, any>

      if (type === "server.connected") {
        setConnected(true)
        return
      }
      if (type === "session.created" || type === "session.updated" || type === "session.deleted") {
        refreshSessions()
        if (!d.sessionID || d.sessionID === current()) refreshSessions()
        return
      }

      const sid = d.sessionID as string | undefined
      if (sid && sid !== current()) return

      switch (type) {
        case "session.execution.started":
          setBusy(true)
          return
        case "session.text.started":
          setLive({ id: (d.assistantMessageID as string) ?? "", text: "" })
          scrollDown()
          return
        case "session.text.delta":
          setLive((prev) =>
            prev && prev.id === d.assistantMessageID
              ? { id: prev.id, text: prev.text + ((d.delta as string) ?? "") }
              : { id: (d.assistantMessageID as string) ?? "", text: (d.delta as string) ?? "" },
          )
          scrollDown()
          return
        case "session.text.ended":
          setLive({ id: (d.assistantMessageID as string) ?? "", text: (d.text as string) ?? "" })
          scrollDown()
          return
        case "session.usage.updated": {
          const cost = Number(d.cost ?? 0)
          const out = Number(d.tokens?.output ?? 0)
          setUsage(`${out} ток. · $${cost.toFixed(4)}`)
          return
        }
        case "session.execution.succeeded":
        case "session.execution.failed":
        case "session.execution.cancelled":
          setBusy(false)
          setLive(null)
          reloadMessages()
          refreshSessions()
          return
      }
    })
    onCleanup(stop)
  })

  const sendKey = (e: KeyboardEvent) => {
    if (e.key === "Enter" && !e.shiftKey) {
      e.preventDefault()
      void send()
    }
  }

  return (
    <div class="app">
      <header class="bar">
        <button
          class="icon-btn"
          aria-label="Сессии"
          onClick={() => {
            setView("list")
            refreshSessions()
          }}
        >
          {view() === "chat" ? "‹" : "≡"}
        </button>

        <div class="bar-title">
          <Show when={view() === "chat" && currentSession()} fallback={<span class="wordmark">opencode</span>}>
            <span class="title-text">{currentSession()?.title || currentSession()?.slug || "сессия"}</span>
            <span class="subtitle">{shortDir(currentSession()?.location?.directory)}</span>
          </Show>
        </div>

        <span class={`dot ${connected() ? "on" : "off"}`} title={connected() ? "связь есть" : "нет связи"} />
      </header>

      <Show when={err()}>
        <div class="toast" onClick={() => setErr(null)}>
          {err()}
          <span class="toast-x">×</span>
        </div>
      </Show>

      <Show when={view() === "list"}>
        <div class="pane" ref={listRef}>
          <button class="new-btn" onClick={() => setNewOpen((v) => !v)}>
            <span class="plus">+</span> новая сессия
          </button>

          <Show when={newOpen()}>
            <div class="card">
              <label class="field">
                <span class="label">название</span>
                <input
                  value={newTitle()}
                  onInput={(e) => setNewTitle(e.currentTarget.value)}
                  placeholder="например: правлю бота"
                  autocomplete="off"
                />
              </label>

              <label class="field">
                <span class="label">рабочая папка</span>
                <input
                  value={newDir()}
                  onInput={(e) => setNewDir(e.currentTarget.value)}
                  placeholder={DEFAULT_DIR}
                  autocapitalize="off"
                  autocorrect="off"
                  spellcheck={false}
                />
              </label>

              <label class="field">
                <span class="label">модель</span>
                <Show
                  when={models().length}
                  fallback={<span class="hint">модели ещё не загрузились — возьмём модель по умолчанию</span>}
                >
                  <select value={pickedModel()} onChange={(e) => setPickedModel(e.currentTarget.value)}>
                    <For each={models()}>
                      {(m) => <option value={`${m.model.providerID}/${m.model.id}`}>{m.name}</option>}
                    </For>
                  </select>
                </Show>
              </label>

              <button class="primary" onClick={createNew}>
                создать
              </button>
            </div>
          </Show>

          <div class="list">
            <For each={sessions()} fallback={<p class="empty">пока пусто. создай первую сессию.</p>}>
              {(s) => (
                <div class="row" onClick={() => openSession(s.id)}>
                  <div class="row-main">
                    <span class="row-title">{s.title || s.slug || "без названия"}</span>
                    <span class="row-meta">
                      {shortDir(s.location?.directory)} · {relTime(s.time?.updated ?? s.time?.created)}
                    </span>
                  </div>
                  <button
                    class="row-del"
                    aria-label="удалить"
                    onClick={(e) => {
                      e.stopPropagation()
                      void removeSession(s.id)
                    }}
                  >
                    ×
                  </button>
                </div>
              )}
            </For>
          </div>
        </div>
      </Show>

      <Show when={view() === "chat"}>
        <div class="pane chat" ref={scroller}>
          <Show
            when={messages().length || live()}
            fallback={<p class="empty">пусто. напиши первое сообщение.</p>}
          >
            <For each={messages()}>
              {(m) => (
                <Show when={m.type !== "idle" && (messageText(m) || toolParts(m).length)}>
                  <div class={`msg ${m.type === "user" ? "user" : "assistant"}`}>
                    <div class="msg-head">
                      <span class="who">{m.type === "user" ? "ты" : "агент"}</span>
                      <span class="when">
                        {m.time?.created ? new Date(m.time.created).toLocaleTimeString("ru-RU", { hour: "2-digit", minute: "2-digit" }) : ""}
                      </span>
                    </div>
                    <Show when={messageText(m)}>
                      <div class="msg-body">{messageText(m)}</div>
                    </Show>
                    <For each={toolParts(m)}>
                      {(p) => <div class="tool">{toolLabel(p)}</div>}
                    </For>
                  </div>
                </Show>
              )}
            </For>

            <Show when={live()}>
              {(l) => (
                <div class="msg assistant streaming">
                  <div class="msg-head">
                    <span class="who">агент</span>
                  </div>
                  <div class="msg-body">
                    {l().text}
                    <span class="caret" />
                  </div>
                </div>
              )}
            </Show>
          </Show>
        </div>

        <div class="composer">
          <div class="composer-info">
            <span class="pill" onClick={() => setView("list")}>
              {modelLabel()}
            </span>
            <Show when={usage()}>
              <span class="usage">{usage()}</span>
            </Show>
            <Show when={busy()}>
              <span class="busy">работает…</span>
            </Show>
          </div>
          <div class="composer-row">
            <span class="prompt-glyph">›</span>
            <textarea
              rows={1}
              value={input()}
              placeholder="написать агенту…"
              onInput={(e) => setInput(e.currentTarget.value)}
              onKeyDown={sendKey}
              autocomplete="off"
              autocapitalize="sentences"
            />
            <button class="send" disabled={!input().trim() || busy()} onClick={send} aria-label="отправить">
              ↑
            </button>
          </div>
        </div>
      </Show>
    </div>
  )
}
