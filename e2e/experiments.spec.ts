import { test, expect, Page } from "@playwright/test";
import * as fs from "fs";
import * as path from "path";

// TC-1.17.1 (AC-1.17.8): the two seeded experiments on "support-tickets" ("baseline" and
// "escalation-fix", dev.exs). At 1440 px the compare table shows and the desktop-only
// message is hidden; at 390 px it is the other way round, and the list and one
// experiment's results fit the screen as one card per row with no horizontal scroll.

const shotDir = process.env.SCREENSHOT_DIR;
const desktopOnly =
  "Comparing experiments needs a screen at least 1024 px wide. Open this page on a desktop.";

async function shot(page: Page, name: string) {
  if (shotDir) {
    fs.mkdirSync(shotDir, { recursive: true });
    await page.screenshot({ path: path.join(shotDir, name), fullPage: true });
  }
}

async function connected(page: Page) {
  await page.waitForSelector("[data-phx-main].phx-connected");
}

async function noHorizontalScroll(page: Page, width: number) {
  const scrollWidth = await page.evaluate(() => document.documentElement.scrollWidth);
  expect(scrollWidth).toBeLessThanOrEqual(width);
}

// From the list, open "baseline" and compare it with "escalation-fix".
async function openCompare(page: Page) {
  await page.goto("/cupel");
  await connected(page);
  await page.click("#cupel-nav-experiments");
  await expect(page).toHaveURL(/\/cupel\/experiments$/);
  await page.locator("tr.cupel-experiment a", { hasText: /^baseline$/ }).click();
  await expect(page.locator("#experiment-status")).toHaveText("Finished: 5 examples");
  await shot(page, "experiment-1440.png");

  const select = page.locator("#compare-with-select");
  const option = select.locator("option", { hasText: "escalation-fix" });
  await select.selectOption({ value: (await option.getAttribute("value"))! });
  await page.click("#compare-with button[type=submit]");
  await expect(page).toHaveURL(/\/cupel\/experiments\/compare\?a=\d+&b=\d+$/);
  await connected(page);
}

test.describe("at 1440 px", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  test("the compare table shows and the desktop-only message is hidden", async ({ page }) => {
    await page.goto("/cupel/experiments");
    await connected(page);
    await expect(page.locator("tr.cupel-experiment").first()).toBeVisible();
    await shot(page, "experiments-1440.png");

    await openCompare(page);
    const rows = page.locator("tr.cupel-compare-row");
    await expect(rows).toHaveCount(5);
    await expect(rows.first()).toBeVisible();
    await expect(page.locator("#compare-desktop-only")).toBeHidden();
    await shot(page, "compare-1440.png");
  });
});

test.describe("at 390 px", () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true });

  test("compare shows only the message; list and results are cards", async ({ page }) => {
    await page.setViewportSize({ width: 1440, height: 900 });
    await openCompare(page);
    await expect(page.locator("tr.cupel-compare-row").first()).toBeVisible();

    await page.setViewportSize({ width: 390, height: 844 });
    await expect(page.locator("#compare")).toBeHidden();
    await expect(page.locator("#compare-desktop-only")).toBeVisible();
    await expect(page.locator("#compare-desktop-only")).toHaveText(desktopOnly);
    await noHorizontalScroll(page, 390);
    await shot(page, "compare-390.png");

    await page.goto("/cupel/experiments");
    await connected(page);
    const card = page.locator("tr.cupel-experiment").first();
    await expect(card).toBeVisible();
    // A card, not a table row: its cells wrap inside the screen.
    expect(await card.evaluate((n) => getComputedStyle(n).display)).toBe("flex");
    await noHorizontalScroll(page, 390);
    await shot(page, "experiments-390.png");

    await card.locator("a").first().tap();
    await expect(page.locator("#experiment-status")).toBeVisible();
    await connected(page);
    await expect(page.locator("tr.cupel-result").first()).toBeVisible();
    await noHorizontalScroll(page, 390);

    const button = page.locator("#compare-with button[type=submit]");
    expect((await button.boundingBox())!.height).toBeGreaterThanOrEqual(44);
    const select = page.locator("#compare-with-select");
    expect((await select.boundingBox())!.height).toBeGreaterThanOrEqual(44);
    await shot(page, "experiment-390.png");
  });

  test("an unknown experiment shows the not-found text", async ({ page }) => {
    await page.goto("/cupel/experiments/999999999");
    await connected(page);
    await expect(page.locator("#experiment-not-found")).toHaveText(
      "This experiment does not exist, or it is outside the scopes you can see."
    );
    await noHorizontalScroll(page, 390);
    await shot(page, "experiment-not-found-390.png");
  });
});
