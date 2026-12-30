import path from "node:path"
import { defineConfig } from "vite"
import react from "@vitejs/plugin-react"
import tailwindcss from "@tailwindcss/vite"

// https://vite.dev/config/
export default defineConfig({
  // Served from any path, such as a server's /console/.
  base: "./",
  plugins: [react(), tailwindcss()],
  // The licences of the packages in the scripts. THIRD_PARTY_NOTICES.md holds
  // those of what comes in otherwise.
  build: { license: { fileName: "licenses.txt" } },
  resolve: {
    alias: {
      "@": path.resolve(import.meta.dirname, "./src"),
    },
  },
})
