import { test, expect, Page } from "@playwright/test";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { createChannel, gotoLive, openDetails, send, timeline } from "./helpers";

// Check in round 2, flows from the verify plan beyond check-in.spec.ts's
// C1–C10: a Stop all hold with a cadence on, a second tab, round 1's press
// with a cadence on, and a press that pokes an idle delegate.
const db = process.env.CANOPY_DB || path.resolve("../canopy_e2e.db");
const sql = (q: string) => execFileSync("sqlite3", ["-cmd", ".timeout 5000", db, q], { encoding: "utf8" }).trim();

const caret = (page: Page) => page.locator("#check-in-cadence");
const menu = (page: Page) => page.locator("#check-in-menu");
const label = (page: Page) => page.locator("#check-in-every");
const statusPosts = (page: Page) => timeline(page).locator("article", { hasText: "Check-in: this channel's work" });

async function setEvery(page: Page, choice: string) {
  await expect(page.locator('[phx-hook="AutoDismiss"]:visible')).toHaveCount(0, { timeout: 10_000 });
  await caret(page).click();
  await expect(menu(page)).toBeVisible();
  await menu(page).locator("[role=menuitemradio]", { hasText: choice }).click();
  await expect(menu(page)).toBeHidden();
}

test.describe("check in: cadence, verify flows", () => {
  test("Stop all with a cadence on reads paused until you reply; a press lifts it", async ({ page }) => {
    await createChannel(page);
    await setEvery(page, "Every 15 minutes");
    await send(page, "Run the checkout suite under load slowly.");
    await expect(page.locator('section[id^="telemetry-"]').first()).toBeVisible({ timeout: 20_000 });
    await page.locator("#stop-all").click();
    await expect(page.locator("#paused-bar")).toContainText("Stopped.");

    await expect(caret(page)).toHaveAttribute("data-paused", "Paused until you reply");
    await expect(page.locator("#check-in")).toHaveAttribute("title", /every 15 minutes · paused until you reply/);
    await openDetails(page);
    await expect(page.locator("#details-check-in-cadence")).toContainText("Paused until you reply");

    await page.locator("#check-in").click();
    await expect(page.locator("#paused-bar")).toHaveCount(0);
    await expect(page.locator("#details-check-in-cadence")).not.toContainText("Paused");
    await expect(caret(page)).not.toHaveAttribute("data-paused", /Paused/);
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
  });

  test("a second tab's label follows without a reload", async ({ page, context }) => {
    const id = await createChannel(page);
    const other = await context.newPage();
    await gotoLive(other, `/channels/${id}`);
    await expect(other.locator("#check-in")).toHaveText(/^\s*Check in\s*$/);

    await setEvery(page, "Every 15 minutes");
    await expect(other.locator("#check-in")).toHaveText(/Check in\s*·\s*15m/);
    await expect(other.locator("#check-in-cadence")).toHaveAttribute("data-every", "15m");

    await setEvery(page, "Off");
    await expect(other.locator("#check-in-every")).toHaveCount(0);
    await other.close();
  });

  test("round 1's press still works with a cadence on: line, spinner, status post", async ({ page }) => {
    await createChannel(page);
    await setEvery(page, "Every 5 minutes");
    const button = page.locator("#check-in");
    await button.click();
    await expect(timeline(page).getByText(/You asked @backend to check in/)).toHaveCount(1);
    await expect(button).toHaveAttribute("aria-busy", "true");
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
    // the cadence is untouched by the press
    await expect(label(page)).toHaveText(/5m/);
  });

  test("the caret menu: ↑ wraps, a letter jumps, Space chooses, Tab and a click outside close", async ({ page }) => {
    await createChannel(page);
    await expect(page.locator('[phx-hook="AutoDismiss"]:visible')).toHaveCount(0, { timeout: 10_000 });
    const item = (name: string) => menu(page).locator("[role=menuitemradio]", { hasText: name });
    await caret(page).focus();
    await page.keyboard.press("Space");
    await expect(item("Off")).toBeFocused();
    await page.keyboard.press("ArrowUp");
    await expect(item("Every hour")).toBeFocused();
    await page.keyboard.press("e");
    await expect(item("Every 5 minutes")).toBeFocused();
    await page.keyboard.press("e");
    await expect(item("Every 15 minutes")).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(menu(page)).toBeHidden();
    await expect(caret(page)).toHaveAttribute("aria-expanded", "false");
    await expect(label(page)).toHaveCount(0);

    await caret(page).click();
    await expect(menu(page)).toBeVisible();
    await page.locator("#timeline").click({ position: { x: 20, y: 20 } });
    await expect(menu(page)).toBeHidden();
    await expect(label(page)).toHaveCount(0);
    await expect(timeline(page).getByText(/You set @backend/)).toHaveCount(0);

    await caret(page).focus();
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("Space");
    await expect(menu(page)).toBeHidden();
    await expect(label(page)).toHaveText(/5m/);
  });

  test("1440 with Details open: the label folds to the icon, 15m and the caret, and nothing overlaps", async ({ page }) => {
    await createChannel(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await setEvery(page, "Every 15 minutes");
    await openDetails(page);
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    const m = await page.evaluate(() => {
      const row = document.getElementById("channel-header-row")!;
      const group = document.getElementById("check-in-group");
      return { fits: row.scrollWidth <= row.clientWidth + 1, shown: Boolean(group && group.offsetParent) };
    });
    expect(m.fits).toBe(true);
    if (m.shown) {
      await expect(label(page)).toContainText("15m");
      await expect(caret(page)).toBeVisible();
    } else {
      await expect(page.locator("#details-check-in-cadence-change")).toBeVisible();
    }
  });

  test("a press pokes an idle delegate after its status post", async ({ page }) => {
    const id = await createChannel(page);
    const backend = sql(`SELECT id FROM agents WHERE name = 'backend'`);
    const reviewer = sql(`SELECT id FROM agents WHERE name = 'reviewer'`);
    const ago = new Date(Date.now() - 30 * 60_000).toISOString().replace("Z", "");
    sql(`INSERT OR IGNORE INTO channel_agents (channel_id, agent_id, inserted_at) VALUES ('${id}', '${reviewer}', '${ago}')`);
    // written straight to the database: routed, it would wake the reviewer
    const dl = `dl_E2EPOKE${Date.now().toString(36).toUpperCase()}`;
    sql(
      `INSERT INTO delegations (id, channel_id, from_agent_id, to_agent_id, description, status, inserted_at, updated_at) ` +
        `VALUES ('${dl}', '${id}', '${backend}', '${reviewer}', 'Review the parser', 'requested', '${ago}', '${ago}')`
    );

    await page.locator("#check-in").click();
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    const poke = timeline(page).locator("article", { hasText: `${dl}: where does it stand?` });
    await expect(poke).toHaveCount(1, { timeout: 15_000 });
    await expect(poke).toContainText("@reviewer");
    await page.screenshot({ path: process.env.POKE_SHOT || "/tmp/ci2-poke.png" });
  });
});
