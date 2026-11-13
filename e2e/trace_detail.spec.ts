import { test, expect, Page } from "@playwright/test";
import * as fs from "fs";
import * as path from "path";

// TC-1.12.1 (AC-1.12.7, AC-1.12.8): the seeded agent trace. The root's toggle hides its
// children on the client with no websocket frame; at 390 px the tree is an indented list
// of 44 px targets with no horizontal scroll, and on a tree taller than the screen,
// selecting a span brings the panel, below the tree, into view.

const shotDir = process.env.SCREENSHOT_DIR;
const traceId = "0af7651916cd43dd8448eb211c80319c";
const root = "a000000000000001";
const llm = "a000000000000002";
const failed = "a000000000000004";
const longTraceId = "0af7651916cd43dd8448eb211c80319d";
const longRoot = "b000000000000000";
const longFailed = "b000000000000001";

async function shot(page: Page, name: string) {
  if (shotDir) {
    fs.mkdirSync(shotDir, { recursive: true });
    await page.screenshot({ path: path.join(shotDir, name), fullPage: true });
  }
}

async function open(page: Page) {
  await page.goto(`/cupel/traces/${traceId}`);
  await page.waitForSelector("[data-phx-main].phx-connected");
}

test.describe("at 1440 px", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  test("the root's toggle collapses its children on the client", async ({ page }) => {
    let framesSent = 0;
    page.on("websocket", (ws) => ws.on("framesent", () => framesSent++));

    await open(page);
    const toggle = page.locator(`#span-toggle-${root}`);
    const children = page.locator(`#span-children-${root}`);
    await expect(toggle).toHaveAttribute("aria-expanded", "true");
    await expect(children).toBeVisible();

    const before = framesSent;
    await toggle.click();
    await expect(children).toBeHidden();
    await expect(toggle).toHaveAttribute("aria-expanded", "false");
    await page.waitForTimeout(300);
    expect(framesSent).toBe(before);

    await toggle.click();
    await expect(children).toBeVisible();
    await expect(toggle).toHaveAttribute("aria-expanded", "true");

    // The error span is selected by default; then the llm span's messages.
    await expect(page.locator("#span-error")).toBeVisible();
    await shot(page, "trace-detail-1440.png");

    await page.click(`#span-select-${llm}`);
    await expect(page).toHaveURL(new RegExp(`\\?span=${llm}$`));
    await expect(page.locator("#span-input-message-0")).toContainText("system");
    await expect(page.locator("#span-input-message-1")).toContainText("E-104");
    await shot(page, "trace-detail-llm-1440.png");
  });
});

test.describe("at 390 px", () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true });

  test("an indented list of 44 px targets, the panel below", async ({ page }) => {
    await open(page);
    // Start from the root so the error span's panel has to come into view.
    await page.goto(`/cupel/traces/${traceId}?span=${root}`);
    await page.waitForSelector("[data-phx-main].phx-connected");

    const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
    expect(scrollWidth).toBeLessThanOrEqual(390);

    const heights = await page
      .locator(".cupel-span-select")
      .evaluateAll((nodes) => nodes.map((n) => n.getBoundingClientRect().height));
    expect(heights.length).toBe(5);
    for (const h of heights) expect(h).toBeGreaterThanOrEqual(44);

    // Children are indented under their parent.
    const rootBox = await page.locator(`#span-select-${root}`).boundingBox();
    const childBox = await page.locator(`#span-select-${failed}`).boundingBox();
    expect(childBox!.x).toBeGreaterThan(rootBox!.x);

    // The panel sits below the tree.
    const treeBox = await page.locator(".cupel-span-tree").boundingBox();
    const panelBox = await page.locator("#cupel-span-panel").boundingBox();
    expect(panelBox!.y).toBeGreaterThanOrEqual(treeBox!.y + treeBox!.height);

    await page.evaluate(() => window.scrollTo(0, 0));
    await page.tap(`#span-select-${failed}`);
    await expect(page.locator("#span-error")).toBeVisible();

    const after = await page.evaluate(() => document.documentElement.scrollWidth);
    expect(after).toBeLessThanOrEqual(390);
    await shot(page, "trace-detail-390.png");
  });

  // AC-1.12.8 on the seeded 21-span trace: its tree is taller than the screen, so the
  // panel starts below the fold, and only the cupel:scroll-to dispatch brings it up. The
  // tapped row is near the top, so Playwright's own scroll-before-tap does not move it.
  test("selecting a span scrolls the panel below the fold into view", async ({ page }) => {
    await page.goto(`/cupel/traces/${longTraceId}?span=${longRoot}`);
    await page.waitForSelector("[data-phx-main].phx-connected");
    await page.evaluate(() => window.scrollTo(0, 0));

    const panel = page.locator("#cupel-span-panel");
    const viewportHeight = page.viewportSize()!.height;
    const panelTop = async () => (await panel.boundingBox())!.y;
    expect(await panelTop()).toBeGreaterThan(viewportHeight);

    await page.tap(`#span-select-${longFailed}`);
    await expect(page.locator("#span-error")).toContainText("step_1 failed");
    await expect.poll(panelTop).toBeLessThan(viewportHeight);
    expect(await panelTop()).toBeGreaterThanOrEqual(0);
  });

  test("an unknown trace shows the empty state", async ({ page }) => {
    await page.goto("/cupel/traces/ffffffffffffffffffffffffffffffff");
    await page.waitForSelector("[data-phx-main].phx-connected");

    await expect(page.locator("#cupel-trace-empty")).toHaveText(
      "This trace has no spans, or they were pruned."
    );
    await expect(page.locator("#cupel-back")).toHaveAttribute("href", "/cupel");
    await shot(page, "trace-detail-empty-390.png");
  });
});
