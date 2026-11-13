import { defineConfig, devices } from "@playwright/test";

// Runs the dashboard specs against the demo host (`mix dev`, dev.exs) on port 4040.
// SCREENSHOT_DIR, when set, is where the specs save their screenshots.
export default defineConfig({
  testDir: ".",
  testMatch: "*.spec.ts",
  fullyParallel: true,
  retries: 0,
  reporter: [["list"]],
  use: {
    baseURL: "http://127.0.0.1:4040",
    ...devices["Desktop Chrome"],
  },
  webServer: {
    command: "mix dev",
    cwd: "..",
    port: 4040,
    reuseExistingServer: !process.env.CI,
    timeout: 180_000,
  },
});
