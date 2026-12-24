import { defineConfig } from "vite";

export default defineConfig({
  // `limen run` serves what `npm run build` leaves there
  build: { outDir: "../page", emptyOutDir: true },
  // `npm run dev` serves the page, and asks the program for the API
  server: { proxy: { "/api": "http://127.0.0.1:8080" } },
});
