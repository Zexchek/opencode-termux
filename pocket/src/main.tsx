import { render } from "solid-js/web"
import "./app.css"
import { App } from "./app"

const root = document.getElementById("root")
if (!root) throw new Error("нет #root")

render(() => <App />, root)

// Без service worker браузер не предложит «Установить приложение».
// localhost считается безопасным контекстом, так что установка работает.
if ("serviceWorker" in navigator) {
  window.addEventListener("load", () => {
    navigator.serviceWorker.register("/sw.js").catch(() => {})
  })
}
