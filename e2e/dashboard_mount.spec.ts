import { test, expect, Page } from "@playwright/test";
import * as fs from "fs";
import * as path from "path";

// TC-1.10.1 (AC-1.10.8): the dashboard mount at phone width is styled, connected and has no
// horizontal scroll; the locked mount answers 403 with the no-resolver string.

const shotDir = process.env.SCREENSHOT_DIR;

async function shot(page: Page, name: string) {
  if (shotDir) {
    fs.mkdirSync(shotDir, { recursive: true });
    await page.screenshot({ path: path.join(shotDir, name), fullPage: true });
  }
}

// The font stack cupel.css sets on body.cupel and #cupel-nav.
const cssFont = fs
  .readFileSync(path.join(__dirname, "..", "assets", "css", "cupel.css"), "utf8")
  .match(/--cupel-font:\s*([^;]+);/)![1]
  .trim();

const normalize = (s: string) => s.replace(/\s+/g, "").replace(/'/g, '"');

for (const width of [390, 1440]) {
  test.describe(`at ${width} px`, () => {
    test.use({ viewport: { width, height: 844 } });

    test("the mount is styled, connected and fits the width", async ({ page }) => {
      await page.goto("/cupel");
      await page.waitForSelector("[data-phx-main].phx-connected");

      const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
      expect(scrollWidth).toBeLessThanOrEqual(width);

      await expect(page.locator("#cupel-nav-traces")).toHaveAttribute("aria-current", "page");

      // G30 (AC-1.10.8): every navigation link, not only the current one, is at least 44 px.
      const links = page.locator("#cupel-nav a");
      const ids = await links.evaluateAll((els) => els.map((el) => el.id));
      expect(ids).toEqual(["cupel-nav-traces", "cupel-nav-datasets", "cupel-nav-experiments"]);
      for (const id of ids) {
        const box = await page.locator(`#${id}`).boundingBox();
        expect(box!.height, `#${id} height`).toBeGreaterThanOrEqual(44);
      }

      // Header and navigation share one row.
      const brand = await page.locator(".cupel-brand").boundingBox();
      const nav = await page.locator("#cupel-nav").boundingBox();
      expect(Math.abs(brand!.y + brand!.height / 2 - (nav!.y + nav!.height / 2))).toBeLessThan(4);

      const font = await page
        .locator("#cupel-nav")
        .evaluate((el) => getComputedStyle(el).fontFamily);
      expect(normalize(font)).toBe(normalize(cssFont));

      await shot(page, `cupel-mount-${width}.png`);
    });

    test("the locked mount answers 403 with the no-resolver string", async ({ page }) => {
      const response = await page.goto("/cupel-locked");
      // The LiveView redirects to /cupel-locked/forbidden, which answers 403.
      expect(page.url()).toMatch(/\/cupel-locked\/forbidden$/);
      expect(response!.status()).toBe(403);
      await expect(page.locator("#cupel-forbidden")).toHaveText(
        "Cupel needs a resolver before it can show this page."
      );

      const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
      expect(scrollWidth).toBeLessThanOrEqual(width);

      await shot(page, `cupel-locked-${width}.png`);
    });
  });
}
