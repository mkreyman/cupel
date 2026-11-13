import { test, expect, Page, BrowserContext } from "@playwright/test";
import * as fs from "fs";
import * as path from "path";

// TC-1.16.1 (AC-1.16.5, AC-1.16.1, AC-1.16.4): from the seeded agent trace's failing tool
// span to a new dataset, then the datasets screens at 390 px and the copy buttons, with a
// clipboard, with none (navigator.clipboard undefined outside a secure context) and with
// one that refuses the write.

const shotDir = process.env.SCREENSHOT_DIR;
const traceId = "0af7651916cd43dd8448eb211c80319c";
const failed = "a000000000000004";
const copied = "Copied";
const copyFailed = "Copy failed. Select the text and copy it by hand.";

async function shot(page: Page, name: string) {
  if (shotDir) {
    fs.mkdirSync(shotDir, { recursive: true });
    await page.screenshot({ path: path.join(shotDir, name), fullPage: true });
  }
}

async function connected(page: Page) {
  await page.waitForSelector("[data-phx-main].phx-connected");
}

async function noHorizontalScroll(page: Page) {
  const width = await page.evaluate(() => document.documentElement.scrollWidth);
  expect(width).toBeLessThanOrEqual(390);
}

// Adds the failing span to a new dataset named `name` and returns the dataset's path.
async function addToNewDataset(page: Page, name: string): Promise<string> {
  await page.goto(`/cupel/traces/${traceId}?span=${failed}`);
  await connected(page);
  await expect(page.locator("#span-name")).toHaveText("create_ticket");

  await page.click("#add-to-dataset");
  await expect(page.locator("#add-to-dataset-form")).toBeVisible();
  await page.selectOption("#add-to-dataset-select", "new");
  await page.fill("#add-to-dataset-name", name);
  await page.click("#add-to-dataset-submit");

  await expect(page.locator("#flash-info")).toHaveText(`Added to ${name}.`);
  const link = page.locator("#cupel-span-panel #added-to-dataset-link");
  await expect(link).toBeVisible();
  return (await link.getAttribute("href"))!;
}

async function openRunPanel(page: Page, datasetPath: string) {
  await page.goto(datasetPath);
  await connected(page);
  await page.click("#run-experiment");
  await expect(page.locator("#run-experiment-panel")).toBeVisible();
}

// AC-1.16.1 against a fresh database: run with CUPEL_DEMO_SEED=none (and a new
// DATABASE_URL), which seeds no traces and no datasets, so the list shows its empty state.
test("a fresh database shows no datasets", async ({ page }) => {
  test.skip(process.env.CUPEL_DEMO_SEED !== "none", "needs CUPEL_DEMO_SEED=none");
  await page.goto("/cupel/datasets");
  await connected(page);
  await expect(page.locator("#datasets-empty")).toHaveText(
    'No datasets yet. Open a trace, select a span and choose "Add to dataset".'
  );
  await expect(page.locator("tr.cupel-dataset")).toHaveCount(0);
});

test.describe("at 1440 px", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  test("a failing span becomes an example of a new dataset", async ({ page }) => {
    const name = `tickets-e2e-${Date.now()}`;
    const datasetPath = await addToNewDataset(page, name);
    await shot(page, "add-to-dataset-1440.png");

    // A second submit adds nothing.
    await page.click("#add-to-dataset-submit");
    await expect(page.locator("#flash-info")).toHaveText(`Already in ${name}.`);

    await page.click("#added-to-dataset-link");
    await expect(page).toHaveURL(new RegExp(`${datasetPath}$`));
    await connected(page);
    const rows = page.locator("tr.cupel-example");
    await expect(rows).toHaveCount(1);
    await expect(rows.first().locator(".cupel-cell-input")).toContainText("Printer error E-104");
    await expect(rows.first().locator("a", { hasText: "From trace" })).toHaveAttribute(
      "href",
      `/cupel/traces/${traceId}?span=${failed}`
    );
    await shot(page, "dataset-1440.png");

    await page.click("#cupel-nav-datasets");
    await expect(page.locator("#cupel-nav-datasets")).toHaveAttribute("aria-current", "page");
    await expect(page.locator("#datasets a", { hasText: name })).toBeVisible();
    await shot(page, "datasets-1440.png");
  });

  test("an unknown dataset shows the not-found state", async ({ page }) => {
    await page.goto("/cupel/datasets/999999999");
    await connected(page);
    await expect(page.locator("#dataset-not-found")).toHaveText(
      "This dataset does not exist, or it is outside the scopes you can see."
    );
    await shot(page, "dataset-not-found-1440.png");
  });
});

test.describe("at 390 px", () => {
  test.use({ viewport: { width: 390, height: 844 }, hasTouch: true });

  test("one column, no horizontal scroll, 44 px targets", async ({ page }) => {
    const datasetPath = await addToNewDataset(page, `phone-e2e-${Date.now()}`);
    await noHorizontalScroll(page);
    await shot(page, "add-to-dataset-390.png");

    await page.goto("/cupel/datasets");
    await connected(page);
    await noHorizontalScroll(page);
    // One card per row: every row starts at the same x, stacked.
    const boxes = await page
      .locator("tr.cupel-dataset")
      .evaluateAll((rows) => rows.map((r) => r.getBoundingClientRect()));
    expect(boxes.length).toBeGreaterThan(1);
    expect(boxes[1].top).toBeGreaterThanOrEqual(boxes[0].bottom);
    expect(new Set(boxes.map((b) => Math.round(b.left))).size).toBe(1);
    // Within a card the cells stack: the name sits above the created date.
    const first = page.locator("tr.cupel-dataset").first();
    const nameBox = await first.locator(".cupel-cell-name").boundingBox();
    const createdBox = await first.locator(".cupel-cell-started").boundingBox();
    expect(createdBox!.y).toBeGreaterThanOrEqual(nameBox!.y + nameBox!.height);
    await shot(page, "datasets-390.png");

    await page.goto(datasetPath);
    await connected(page);
    await noHorizontalScroll(page);
    const run = await page.locator("#run-experiment").boundingBox();
    expect(run!.height).toBeGreaterThanOrEqual(44);
    const del = await page.locator("tr.cupel-example .cupel-button-danger").first().boundingBox();
    expect(del!.height).toBeGreaterThanOrEqual(44);
    await page.tap("#run-experiment");
    await expect(page.locator("#run-experiment-panel")).toBeVisible();
    await noHorizontalScroll(page);
    await shot(page, "dataset-390.png");
  });
});

test.describe("copy buttons", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  async function datasetPath(page: Page): Promise<string> {
    await page.goto("/cupel/datasets");
    await connected(page);
    return (await page.locator("#datasets .cupel-cell-name a").first().getAttribute("href"))!;
  }

  test("with clipboard-write granted the button reads Copied", async ({ page, context }) => {
    await context.grantPermissions(["clipboard-read", "clipboard-write"]);
    await openRunPanel(page, await datasetPath(page));

    await page.click("#copy-command");
    await expect(page.locator("#copy-command")).toHaveText(copied);
    const text = await page.evaluate(() => navigator.clipboard.readText());
    expect(text).toBe("mix cupel.eval MyApp.SomeEval");
    await shot(page, "run-experiment-copied-1440.png");

    // The label comes back after 2 s.
    await expect(page.locator("#copy-command")).toHaveText("Copy", { timeout: 4000 });
  });

  async function failsWith(context: BrowserContext, page: Page, script: string) {
    const target = await datasetPath(page);
    const failing = await context.newPage();
    await failing.addInitScript(script);
    await openRunPanel(failing, target);
    await failing.click("#copy-command");
    await expect(failing.locator("#copy-command")).toHaveText(copyFailed);
    return failing;
  }

  test("with no clipboard the button reads the failure text", async ({ page, context }) => {
    // A plain delete leaves Chromium's prototype getter in place.
    const failing = await failsWith(
      context,
      page,
      "Object.defineProperty(Navigator.prototype, 'clipboard', {get: () => undefined})"
    );
    await shot(failing, "run-experiment-no-clipboard-1440.png");
  });

  test("with a refused write the button reads the failure text", async ({ page, context }) => {
    await failsWith(
      context,
      page,
      "Clipboard.prototype.writeText = () => Promise.reject(new DOMException('denied', 'NotAllowedError'))"
    );
  });
});
