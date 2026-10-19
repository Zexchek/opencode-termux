import { defineConfig } from "vite"
import solid from "vite-plugin-solid"

// @opencode/ui публикуется как исходники .tsx — Vite должен их компилировать сам,
// поэтому исключаем пакет из предсборки.
export default defineConfig({
  plugins: [solid()],
  optimizeDeps: { exclude: ["@opencode/ui"] },
  build: {
    target: "esnext",
    outDir: "dist",
    emptyOutDir: true,
    // мобильный клиент: чем меньше файлов, тем быстрее старт
    cssCodeSplit: false,
    chunkSizeWarningLimit: 2000,
  },
  server: { host: "127.0.0.1", port: 5173 },
})
