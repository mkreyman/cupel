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
        // G30 (AC-1.11.8): every card, not only the first, has a link target at least
        // 44 px tall, name and status on its first line, and model, tokens, cost and
        // latency on one second line below it.
        const count = await rows.count();
        expect(count).toBeGreaterThan(1);

        for (let i = 0; i < count; i++) {
          const card = rows.nth(i);
          const linkBox = await card.locator(".cupel-cell-name a").boundingBox();
          expect(linkBox!.height, `card ${i} link height`).toBeGreaterThanOrEqual(44);

          // Name and status share the card's first line.
          const status = await card.locator(".cupel-status").boundingBox();
          const statusMid = status!.y + status!.height / 2;
          expect(statusMid).toBeGreaterThan(linkBox!.y);
          expect(statusMid).toBeLessThan(linkBox!.y + linkBox!.height);

          // The second line: model, tokens, cost and latency, in that order, side by side
          // on one row below the first line. A blank cell (a trace with no model, an
          // unpriced model) is hidden by the card CSS; latency is never blank.
          const mids: number[] = [];
          let left = -1;
          for (const cell of ["models", "tokens", "cost", "latency"]) {
            const locator = card.locator(`.cupel-cell-${cell}`);
            const text = (await locator.textContent())!.trim();
            const box = await locator.boundingBox();

            if (text === "") {
              expect(cell, `card ${i}: latency is never blank`).not.toBe("latency");
              expect(box, `card ${i} blank ${cell} is hidden`).toBeNull();
              continue;
            }

            expect(box, `card ${i} ${cell} is shown`).not.toBeNull();
            expect(box!.y, `card ${i} ${cell} below the first line`).toBeGreaterThanOrEqual(
              linkBox!.y + linkBox!.height - 1
            );
            expect(box!.x, `card ${i} ${cell} after the previous cell`).toBeGreaterThan(left);
            left = box!.x;
            mids.push(box!.y + box!.height / 2);
          }
          expect(Math.max(...mids) - Math.min(...mids), `card ${i} second line`).toBeLessThan(4);
        }

        // The seeded traces fill the second line: a model, a token count, a cost and a
        // latency all show on the first card.
        const first = rows.first();
        await expect(first.locator(".cupel-cell-models")).not.toBeEmpty();
        await expect(first.locator(".cupel-cell-tokens")).toHaveText(/\d/);
        await expect(first.locator(".cupel-cell-cost")).toHaveText(/^\$\d/);
        await expect(first.locator(".cupel-cell-latency")).toHaveText(/\d (ms|s)$/);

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
