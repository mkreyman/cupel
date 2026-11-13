import { defineConfig, devices } from "@playwright/test";

// Runs the dashboard specs against the demo host (`mix dev`, dev.exs) on port 4040.
// SCREENSHOT_DIR, when set, is where the specs save their screenshots. PORT, when set,
// targets a demo host on another port (a second worktree's).
const port = Number(process.env.PORT || 4040);

export default defineConfig({
  testDir: ".",
  testMatch: "*.spec.ts",
  fullyParallel: true,
  retries: 0,
  reporter: [["list"]],
  use: {
    baseURL: `http://127.0.0.1:${port}`,
    ...devices["Desktop Chrome"],
  },
  webServer: {
    command: "mix dev",
    cwd: "..",
    port,
    reuseExistingServer: !process.env.CI,
    timeout: 180_000,
  },
});
