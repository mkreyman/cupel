import { test, expect, Page } from "@playwright/test";
import * as fs from "fs";
import * as path from "path";

// TC-1.11.1 (AC-1.11.8): the trace list against the seeded demo host. At 390 px each trace
// is a card with its name and status on one line and a link target at least 44 px tall,
// and nothing scrolls sideways; at 1440 px it is a table. Filtering by status Error leaves
// only error traces.

const shotDir = process.env.SCREENSHOT_DIR;

async function shot(page: Page, name: string) {
  if (shotDir) {
    fs.mkdirSync(shotDir, { recursive: true });
    await page.screenshot({ path: path.join(shotDir, name), fullPage: true });
  }
}

async function noHorizontalScroll(page: Page, width: number) {
  const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
  expect(scrollWidth).toBeLessThanOrEqual(width);
}

for (const width of [390, 1440]) {
  test.describe(`at ${width} px`, () => {
    test.use({ viewport: { width, height: 844 } });

    test("the seeded list, then status Error", async ({ page }) => {
      await page.goto("/cupel");
      await page.waitForSelector("[data-phx-main].phx-connected");

      const rows = page.locator("tr.cupel-trace");
      await expect(rows.first()).toBeVisible();
      await expect(page.locator("#cupel-redactor-banner")).toBeVisible();
      await noHorizontalScroll(page, width);

      if (width === 390) {
        const first = rows.first();
        const link = first.locator(".cupel-cell-name a");
        const linkBox = await link.boundingBox();
        expect(linkBox!.height).toBeGreaterThanOrEqual(44);

        // Name and status share the card's first line.
        const status = await first.locator(".cupel-status").boundingBox();
        const statusMid = status!.y + status!.height / 2;
        expect(statusMid).toBeGreaterThan(linkBox!.y);
        expect(statusMid).toBeLessThan(linkBox!.y + linkBox!.height);

        // The filters stack in one column.
        const fields = page.locator("#cupel-trace-filters .cupel-field");
        const a = await fields.nth(0).boundingBox();
        const b = await fields.nth(1).boundingBox();
        expect(Math.abs(a!.x - b!.x)).toBeLessThan(2);
        expect(b!.y).toBeGreaterThan(a!.y);
      }

      await shot(page, `trace-list-${width}.png`);

      await page.selectOption("#cupel-filter-status", "error");
      await expect(page).toHaveURL(/status=error/);
      await expect(page.locator(".cupel-status").first()).toHaveText("Error");
      const labels = await page.locator("tr.cupel-trace .cupel-status").allTextContents();
      expect(labels.length).toBeGreaterThan(0);
      for (const label of labels) expect(label.trim()).toBe("Error");
      await noHorizontalScroll(page, width);
      await shot(page, `trace-list-errors-${width}.png`);
    });

    test("a filter that matches nothing", async ({ page }) => {
      await page.goto("/cupel?model=none");
      await page.waitForSelector("[data-phx-main].phx-connected");

      await expect(page.locator("#cupel-traces-empty")).toContainText(
        "No traces match these filters."
      );
      await expect(page.locator("#cupel-clear-filters")).toHaveAttribute(
        "href",
        "/cupel?range=30d"
      );
      await noHorizontalScroll(page, width);
      await shot(page, `trace-list-filtered-empty-${width}.png`);
    });
  });
}
