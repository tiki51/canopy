import { test, expect, Page } from "@playwright/test";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { createChannel, gotoLive, openDetails, reload, send, timeline, uniq } from "./helpers";

// Check in round 2 screenshots for review (verify plan §7), each in light and
// dark. Opt-in:  CI2_SHOTS=1 npx playwright test check-in-cadence-shots
// Writes NN-name-<width>-{light,dark}.png to CI2_SHOTS_DIR.
const enabled = process.env.CI2_SHOTS === "1";
const dir = process.env.CI2_SHOTS_DIR || path.resolve("test-results/check-in-cadence-shots");
const db = process.env.CANOPY_DB || path.resolve("../canopy_e2e.db");
const sql = (q: string) => execFileSync("sqlite3", ["-cmd", ".timeout 5000", db, q], { encoding: "utf8" }).trim();

const caret = (page: Page) => page.locator("#check-in-cadence");
const menu = (page: Page) => page.locator("#check-in-menu");
const statusPosts = (page: Page) => timeline(page).locator("article", { hasText: "Check-in: this channel's work" });

const sizes: Record<number, { width: number; height: number }> = {
  1440: { width: 1440, height: 900 },
  1024: { width: 1024, height: 768 },
  390: { width: 390, height: 844 },
};

async function theme(page: Page, t: "light" | "dark") {
  await page.evaluate((t) => {
    localStorage.setItem("phx:theme", t);
    document.documentElement.setAttribute("data-theme", t);
    document.documentElement.setAttribute("data-theme-source", "user");
  }, t);
}

async function settled(page: Page) {
  await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
  await page.waitForFunction(() => document.getAnimations().every((a) => a.playState !== "running"));
}

async function shot(page: Page, name: string) {
  const w = page.viewportSize()!.width;
  for (const t of ["light", "dark"] as const) {
    await theme(page, t);
    await page.waitForTimeout(250);
    await page.screenshot({ path: `${dir}/${name}-${w}-${t}.png` });
  }
  await theme(page, "light");
}

async function size(page: Page, w: number) {
  await page.setViewportSize(sizes[w]);
  await settled(page);
}

async function noToasts(page: Page) {
  await expect(page.locator('[phx-hook="AutoDismiss"]:visible')).toHaveCount(0, { timeout: 10_000 });
}

async function openMenu(page: Page) {
  await noToasts(page);
  await caret(page).click();
  await expect(menu(page)).toBeVisible();
  await settled(page);
}

async function setEvery(page: Page, choice: string) {
  await openMenu(page);
  await menu(page).locator("[role=menuitemradio]", { hasText: choice }).click();
  await expect(menu(page)).toBeHidden();
}

async function closeDetails(page: Page) {
  if (!(await page.locator("#details-check-in-cadence").isVisible())) return;
  // below lg the panel covers the header: its own Back closes it
  const back = page.locator("#details-panel-back");
  await ((await back.isVisible()) ? back : page.locator("#toggle-details")).click();
  await expect(page.locator("#details-check-in-cadence")).toBeHidden();
}

async function openDm(page: Page, name: string) {
  await gotoLive(page, "/");
  await page.locator("#sidebar-new-dm").click();
  await expect(page.locator("#dm-picker-dialog")).toBeVisible();
  await page.locator("#dm-agents label", { hasText: `@${name}` }).first().click();
  const before = page.url();
  await page.locator("#open-dm").click();
  await expect(page).not.toHaveURL(before);
  await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
}

// a press, so the channel has spend, then a limit under it
async function atLimit(page: Page, id: string) {
  await page.locator("#check-in").click();
  await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
  await expect(page.locator("#check-in")).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
  sql(`UPDATE channels SET spend_limit = 0.0001 WHERE id = '${id}'`);
  await reload(page);
}

test.describe("check in cadence shots", () => {
  test.skip(!enabled, "set CI2_SHOTS=1");
  test.beforeAll(() => fs.mkdirSync(dir, { recursive: true }));
  test.setTimeout(180_000);

  test("01–04: header idle, menu with Off, menu with 15m, header 15m", async ({ page }) => {
    const id = await createChannel(page);
    for (const w of [1440, 390]) {
      await size(page, w);
      await noToasts(page);
      await shot(page, "01-header-idle");
      await openMenu(page);
      await shot(page, "02-menu-off");
      await page.keyboard.press("Escape");
    }
    await size(page, 1440);
    await setEvery(page, "Every 15 minutes");
    for (const w of [1440, 390]) {
      await size(page, w);
      await openMenu(page);
      await expect(menu(page)).toContainText(/Next at \d\d:\d\d\./);
      await shot(page, "03-menu-15m");
      await page.keyboard.press("Escape");
      await noToasts(page);
      await shot(page, "04-header-15m");
    }
    await size(page, 1024);
    await gotoLive(page, `/channels/${id}`);
    await openDetails(page);
    await settled(page);
    await shot(page, "04-header-15m-details");
  });

  test("05: at the spend limit, Check in disabled and the caret's footer paused", async ({ page }) => {
    const id = await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await atLimit(page, id);
    await expect(page.locator("#check-in")).toBeDisabled();
    for (const w of [1440, 390]) {
      await size(page, w);
      await noToasts(page);
      await shot(page, "05-limit-header");
      await openMenu(page);
      await expect(menu(page)).toContainText("Paused: at the spend limit.");
      await shot(page, "05-limit-menu");
      await page.keyboard.press("Escape");
    }
  });

  test("06: Details › Automation set, with the Owner row", async ({ page }) => {
    await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    for (const w of [1440, 390]) {
      await size(page, w);
      await openDetails(page);
      await expect(page.locator("#details-check-in-cadence")).toContainText("Check in every 15 minutes");
      await page.locator("#details-check-in-cadence").scrollIntoViewIfNeeded();
      await settled(page);
      await shot(page, "06-details-set");
      await closeDetails(page);
    }
  });

  test("07: Details › Automation paused at the limit, and paused until you reply", async ({ page }) => {
    const id = await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await atLimit(page, id);
    await size(page, 1440);
    await openDetails(page);
    await expect(page.locator("#details-check-in-cadence")).toContainText("Paused: at the spend limit");
    await page.locator("#details-check-in-cadence").scrollIntoViewIfNeeded();
    await shot(page, "07-details-paused-limit");

    await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await send(page, "Run the checkout suite under load slowly.");
    await expect(page.locator('section[id^="telemetry-"]').first()).toBeVisible({ timeout: 20_000 });
    await page.locator("#stop-all").click();
    await expect(page.locator("#paused-bar")).toContainText("Stopped.");
    await expect(page.locator('section[id^="telemetry-"]')).toHaveCount(0, { timeout: 20_000 });
    await openDetails(page);
    await expect(page.locator("#details-check-in-cadence")).toContainText("Paused until you reply");
    await page.locator("#details-check-in-cadence").scrollIntoViewIfNeeded();
    await noToasts(page);
    await shot(page, "07-details-paused-reply");
  });

  test("08: Details › Automation off, and with no owner", async ({ page }) => {
    const id = await createChannel(page);
    await size(page, 1440);
    await openDetails(page);
    await expect(page.locator("#details-check-in-cadence-change")).toHaveText("Set");
    await page.locator("#details-check-in-cadence").scrollIntoViewIfNeeded();
    await noToasts(page);
    await shot(page, "08-details-off");

    sql(`UPDATE channels SET owner_agent_id = NULL WHERE id = '${id}'`);
    await reload(page);
    await openDetails(page);
    await expect(page.locator("#details-check-in-cadence")).toContainText("No owner to check in");
    await page.locator("#details-check-in-cadence").scrollIntoViewIfNeeded();
    await noToasts(page);
    await shot(page, "08-details-no-owner");
  });

  test("09: timeline lines: set, changed, turned off, stopped", async ({ page }) => {
    await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await setEvery(page, "Every hour");
    await setEvery(page, "Off");
    await setEvery(page, "Every 5 minutes");
    await openDetails(page);
    await page.locator("#edit-task").click();
    await page.locator('#task-form select[name="task[status]"]').selectOption("completed");
    await page.locator("#save-task").click();
    await expect(timeline(page).getByText("Scheduled check-ins stopped: the task is done")).toHaveCount(1);
    await closeDetails(page);
    for (const w of [1440, 390]) {
      await size(page, w);
      await noToasts(page);
      await timeline(page).getByText("Scheduled check-ins stopped: the task is done").scrollIntoViewIfNeeded();
      await shot(page, "09-timeline");
    }
  });

  test("10: ⌘K \"check in\" lists the cadence commands under round 1's", async ({ page }) => {
    await createChannel(page);
    for (const w of [1440, 390]) {
      await size(page, w);
      await noToasts(page);
      await page.keyboard.press("ControlOrMeta+k");
      await expect(page.locator("#cmdk-dialog")).toBeVisible();
      await page.keyboard.type("check in");
      await expect(page.locator('#cmdk-list [role=option][aria-selected="true"]')).toHaveAttribute("data-key", "cmd:check-in");
      await settled(page);
      await shot(page, "10-cmdk");
      await page.keyboard.press("Escape");
      await expect(page.locator("#cmdk-dialog")).toBeHidden();
    }
  });

  test("11: HeaderFit last resort at 1024 with Details", async ({ page }) => {
    await createChannel(page, uniq("a-long-channel-name-that-crowds-the-header"));
    await setEvery(page, "Every 15 minutes");
    await size(page, 1024);
    await openDetails(page);
    await settled(page);
    const fit = await page.locator("#channel-header").getAttribute("data-fit");
    test.info().annotations.push({ type: "data-fit", description: fit ?? "" });
    await noToasts(page);
    await shot(page, "11-headerfit-1024-details");
  });

  test("12: a DM's header has the caret; an archived channel's has no group", async ({ page }) => {
    await size(page, 1440);
    await openDm(page, "backend");
    await expect(caret(page)).toBeVisible();
    await noToasts(page);
    await shot(page, "12-dm-header");

    await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await openDetails(page);
    await page.locator("#archive-channel").click();
    await expect(page.locator("#archived-badge")).toBeVisible();
    await expect(page.locator("#check-in-group")).toHaveCount(0);
    await noToasts(page);
    await shot(page, "12-archived-header");
  });

  test("13: a press's status post and its poke", async ({ page }) => {
    const id = await createChannel(page);
    const backend = sql(`SELECT id FROM agents WHERE name = 'backend'`);
    const reviewer = sql(`SELECT id FROM agents WHERE name = 'reviewer'`);
    const ago = new Date(Date.now() - 30 * 60_000).toISOString().replace("Z", "");
    sql(`INSERT OR IGNORE INTO channel_agents (channel_id, agent_id, inserted_at) VALUES ('${id}', '${reviewer}', '${ago}')`);
    const dl = `dl_E2ESHOT${Date.now().toString(36).toUpperCase()}`;
    sql(
      `INSERT INTO delegations (id, channel_id, from_agent_id, to_agent_id, description, status, inserted_at, updated_at) ` +
        `VALUES ('${dl}', '${id}', '${backend}', '${reviewer}', 'Review the parser', 'requested', '${ago}', '${ago}')`
    );
    await page.locator("#check-in").click();
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    const poke = timeline(page).locator("article", { hasText: `${dl}: where does it stand?` });
    await expect(poke).toHaveCount(1, { timeout: 15_000 });
    // the reviewer's own reply to the poke, so the shot is stable
    await page.waitForTimeout(3_000);
    for (const w of [1440, 390]) {
      await size(page, w);
      await noToasts(page);
      await statusPosts(page).first().scrollIntoViewIfNeeded();
      await shot(page, "13-status-and-poke");
    }
  });
});
