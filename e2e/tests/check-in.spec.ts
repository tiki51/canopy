import { test, expect, Page } from "@playwright/test";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { createChannel, gotoLive, openDetails, reload, runCommand, send, timeline, uniq } from "./helpers";

const db = process.env.CANOPY_DB || path.resolve("../canopy_e2e.db");
const sql = (q: string) => execFileSync("sqlite3", ["-cmd", ".timeout 5000", db, q], { encoding: "utf8" }).trim();

// layout.spec.ts checks the whole header at 390; this only checks the button's
// own row and box.
async function expectRowFits(page: Page) {
  await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
  const fits = await page.evaluate(() => {
    const row = document.getElementById("channel-header-row")!;
    const box = document.getElementById("check-in")!.getBoundingClientRect();
    return row.scrollWidth <= row.clientWidth + 1 && box.right <= window.innerWidth + 0.5;
  });
  expect(fits).toBe(true);
}

// The header's Check in: the owner (@backend, on the fake engine) is asked
// where things stand. The spinner follows the runtime, not the click, so a
// fast fake turn can show it for a moment only: the spec records every
// aria-busy value the button takes instead of racing a single read.
async function watchBusy(page: Page) {
  await page.evaluate(() => {
    const w = window as unknown as { __busy: string[] };
    w.__busy = [document.getElementById("check-in")!.getAttribute("aria-busy")!];
    new MutationObserver(() => {
      const button = document.getElementById("check-in");
      const value = button?.getAttribute("aria-busy");
      if (value && w.__busy[w.__busy.length - 1] !== value) w.__busy.push(value);
    }).observe(document.getElementById("channel-header")!, {
      attributes: true,
      attributeFilter: ["aria-busy"],
      subtree: true,
      childList: true,
    });
  });
}

const busyHistory = (page: Page) =>
  page.evaluate(() => (window as unknown as { __busy: string[] }).__busy);

const checkInLines = (page: Page) => timeline(page).getByText(/You asked @backend to check in/);

test.describe("check in", () => {
  test("a press records the line, spins while the owner checks in, and stops when it's done", async ({ page }) => {
    await createChannel(page);
    const button = page.locator("#check-in");
    await expect(button).toHaveAttribute("aria-busy", "false");
    await expect(button).toHaveAttribute("title", /Ask backend where things stand/);

    await watchBusy(page);
    await button.click();

    await expect(checkInLines(page)).toHaveCount(1);
    await expect.poll(() => busyHistory(page), { timeout: 15_000 }).toEqual(["false", "true", "false"]);
    await expect(button).toHaveAttribute("aria-busy", "false");
    // the owner posted its status after the line (the fake's canned check-in)
    await expect(timeline(page).locator("article").last()).toContainText("Check-in: this channel's work");
  });

  test("a second press while it spins flashes and adds no line", async ({ page }) => {
    await createChannel(page);
    const button = page.locator("#check-in");
    await button.click();
    // the fake's check-in turn thinks for FAKE_CHECK_IN_DELAY_MS (2.5 s) first
    await expect(button).toHaveAttribute("aria-busy", "true");
    await expect(button).toHaveAttribute("title", "backend is checking in…");

    await button.click();
    await expect(page.locator("#flash-info")).toContainText("A check-in is already on its way.");
    await expect(checkInLines(page)).toHaveCount(1);
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
  });

  test("behind the owner's turn it queues; a second press adds no line", async ({ page }) => {
    await createChannel(page);
    // the slow activity demo holds @backend's turn on its failing command
    await send(page, "Run the activity demo slowly.");
    await expect(page.locator('section[id^="telemetry-"]').first()).toContainText("is testing", { timeout: 30_000 });

    const button = page.locator("#check-in");
    await button.click();
    await expect(page.locator("#flash-info")).toContainText("Check-in queued: backend will check in after its current turn.");
    await expect(button).toHaveAttribute("aria-busy", "true");
    await expect(checkInLines(page)).toHaveText(/queued behind its current turn/);

    await button.click();
    await expect(page.locator("#flash-info")).toContainText("A check-in is already on its way.");
    await expect(checkInLines(page)).toHaveCount(1);
  });

  test("at phone width it is an icon that still fits and still works", async ({ page }) => {
    const id = await createChannel(page);
    await page.setViewportSize({ width: 390, height: 844 });
    await gotoLive(page, `/channels/${id}`);

    const button = page.locator("#check-in");
    await expect(button).toBeVisible();
    await expect(button.locator("[data-hdr-label]")).toBeHidden();
    await expect(button).toHaveAttribute("aria-label", "Check in");
    await expectRowFits(page);

    await button.click();
    await expect(checkInLines(page)).toHaveCount(1);
  });

  test("Details has a twin in the Owner row", async ({ page }) => {
    await createChannel(page);
    await page.locator("#toggle-details").click();
    const twin = page.locator("#owner-badge #details-check-in");
    await expect(twin).toHaveText("· Check in");

    await twin.click();
    await expect(checkInLines(page)).toHaveCount(1);
  });

  test("⌘K \"Channel: check in\" checks in", async ({ page }) => {
    await createChannel(page);
    // what a user types; E11's agent ("Checks in on Claude Code") also matches it, below the command,
    // and so do the cadence commands ("check in every 5 minutes"), so the row is checked by its key
    await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
    await page.keyboard.press("ControlOrMeta+k");
    await page.keyboard.type("check in");
    await expect(page.locator('#cmdk-list [role=option][aria-selected="true"]')).toHaveAttribute("data-key", "cmd:check-in");
    await page.keyboard.press("Enter");
    await expect(page.locator("#cmdk-dialog")).toBeHidden();
    await expect(checkInLines(page)).toHaveCount(1);
    await expect(page.locator("#check-in-every")).toHaveCount(0);
  });
});

// Verify-step flows (test plan doc_01MAKQ4VM5CCE305ENJMBWXWME, E3–E15).
const statusPosts = (page: Page) => timeline(page).locator("article", { hasText: "Check-in: this channel's work" });

async function claudeAgent(page: Page, prefix: string, fallback = ""): Promise<string> {
  const name = uniq(prefix).replace(/[^a-z0-9-]/g, "");
  await gotoLive(page, "/agents/new");
  await page.getByLabel("Name (slug, used as @name)").fill(name);
  await page.getByLabel("Display name").fill(prefix);
  await page.getByLabel("Role (one line)").fill("Checks in on Claude Code");
  await page.locator("#agent-engine-select").selectOption("claude_code");
  await page.locator("#claude-model").selectOption({ index: 1 });
  await page.locator("#claude-effort").selectOption("low");
  if (fallback) await page.locator("#agent-fallback").selectOption(fallback);
  await page.locator("#save-agent").click();
  await expect(page).toHaveURL(/\/agents\/agt_/);
  return name;
}

async function openDm(page: Page, name: string) {
  await gotoLive(page, "/");
  await page.locator("#sidebar-new-dm").click();
  await expect(page.locator("#dm-picker-dialog")).toBeVisible();
  await page.locator("#dm-agents label", { hasText: `@${name}` }).first().click();
  const before = page.url();
  await page.locator("#open-dm").click();
  await expect(page).not.toHaveURL(before);
  await expect(page.locator("#channel-name")).toContainText(`@${name}`);
  await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
}

test.describe("check in: verify flows", () => {
  test("E3: behind another agent's turn it queues behind the current turn", async ({ page }) => {
    await createChannel(page);
    // one agent at a time is the default; @reviewer's slow turn holds the channel
    await send(page, "@reviewer take your time with the README");
    await expect(page.locator('section[id^="telemetry-"]').first()).toBeVisible({ timeout: 20_000 });

    await page.locator("#check-in").click();
    await expect(page.locator("#flash-info")).toContainText("Check-in queued: backend will check in after the current turn.");
    await expect(checkInLines(page)).toHaveText(/queued behind the current turn/);
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
  });

  test("E4: an owner waiting on a permission card queues it; answering the card lets it run", async ({ page }) => {
    await createChannel(page);
    await send(page, "Please edit notes.txt; this needs a permission.");
    await expect(page.locator('[id^="permission-"]').first()).toContainText("notes.txt", { timeout: 20_000 });

    const button = page.locator("#check-in");
    await button.click();
    await expect(page.locator("#flash-info")).toContainText("Check-in queued: backend will check in after its current turn.");
    await expect(checkInLines(page)).toHaveText(/queued behind its current turn/);
    await expect(button).toHaveAttribute("aria-busy", "true");
    await page.waitForTimeout(1_000);
    await expect(statusPosts(page)).toHaveCount(0);

    await page.locator('[id^="permission-"][id$="-once"]').first().click();
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
  });

  test("E5: a second tab sees the line and the spinner; a reload keeps the spinner", async ({ page, context }) => {
    const id = await createChannel(page);
    const other = await context.newPage();
    await gotoLive(other, `/channels/${id}`);

    await page.locator("#check-in").click();
    await expect(other.locator("#check-in")).toHaveAttribute("aria-busy", "true");
    await expect(checkInLines(other)).toHaveCount(1);
    await reload(other);
    await expect(other.locator("#check-in")).toHaveAttribute("aria-busy", "true");

    await expect(other.locator("#check-in")).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
    await expect(page.locator("#check-in")).toHaveAttribute("aria-busy", "false");
    await other.close();
  });

  test("E6: after Stop all the press lifts the hold and the owner checks in", async ({ page }) => {
    await createChannel(page);
    await send(page, "Run the checkout suite under load slowly.");
    await expect(page.locator('section[id^="telemetry-"]').first()).toBeVisible({ timeout: 20_000 });
    await page.locator("#stop-all").click();
    await expect(page.locator("#paused-bar")).toContainText("Stopped.");
    await expect(page.locator('section[id^="telemetry-"]')).toHaveCount(0, { timeout: 20_000 });

    const button = page.locator("#check-in");
    await expect(button).toHaveAttribute("title", /\(lifts the hold\)$/);
    await button.click();
    await expect(checkInLines(page)).toHaveText(/lifted the hold/);
    await expect(page.locator("#paused-bar")).toHaveCount(0);
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
  });

  test("E8: at the spend limit it is disabled and ⌘K is refused; raising the limit enables it", async ({ page }) => {
    const id = await createChannel(page);
    const button = page.locator("#check-in");
    await button.click();
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });

    sql(`UPDATE channels SET spend_limit = 0.0001 WHERE id = '${id}'`);
    await reload(page);
    await expect(button).toBeDisabled();
    await expect(button).toHaveAttribute("title", "At its spend limit. Raise the limit to check in.");
    await expect(page.locator("#edit-budget")).toHaveClass(/text-error/);

    // "check in" alone can rank an agent whose role says "Checks …" first (see the verify report)
    await runCommand(page, "Channel: check in");
    await expect(page.locator("#flash-error")).toContainText("At its spend limit. Raise the limit to check in.");
    await expect(checkInLines(page)).toHaveCount(1);

    await page.locator("#edit-budget").click();
    await page.locator("#spend-limit").fill("5");
    await page.locator("#save-spend-limit").click();
    await expect(button).toBeEnabled();
  });

  test("E9: archived hides it and ⌘K has no entry; Reopen brings it back", async ({ page }) => {
    await createChannel(page);
    await openDetails(page);
    await page.locator("#archive-channel").click();
    await expect(page.locator("#archived-badge")).toBeVisible();
    await expect(page.locator("#check-in")).toHaveCount(0);
    await expect(page.locator("#details-check-in")).toHaveCount(0);

    await page.keyboard.press("ControlOrMeta+k");
    await expect(page.locator("#cmdk-dialog")).toBeVisible();
    await page.keyboard.type("check in");
    await expect(page.locator("#cmdk-list [role=option]", { hasText: "Channel: check in" })).toHaveCount(0);
    await page.keyboard.press("Escape");

    await page.locator("#reopen-channel").click();
    await expect(page.locator("#check-in")).toBeVisible();
  });

  test("E12: Details open at 1440 leaves an icon; at 1024 the header hides it and Details has the twin", async ({ page }) => {
    await createChannel(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await openDetails(page);
    const button = page.locator("#check-in");
    await expect(button).toBeVisible();
    await expect(button.locator("[data-hdr-label]")).toBeHidden();
    await expect(button).toHaveAttribute("aria-label", "Check in");

    await page.setViewportSize({ width: 1024, height: 768 });
    await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
    const fit = await page.locator("#channel-header").getAttribute("data-fit");
    // whichever level HeaderFit picks, the twin is reachable
    await expect(page.locator("#owner-badge #details-check-in")).toBeVisible();
    test.info().annotations.push({ type: "data-fit@1024", description: fit ?? "" });
    await page.locator("#owner-badge #details-check-in").click();
    await expect(checkInLines(page)).toHaveCount(1);
  });

  test("E14: Changes is gone from the header and opens from Details and ⌘K", async ({ page }) => {
    await createChannel(page);
    for (const w of [1440, 800, 390]) {
      await page.setViewportSize({ width: w, height: 900 });
      await expect(page.locator("#channel-header #open-changes")).toHaveCount(0);
    }
    await page.setViewportSize({ width: 1440, height: 900 });

    await openDetails(page);
    await page.locator("#details-changes").click();
    await expect(page.locator("#changes-modal")).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(page.locator("#changes-modal")).toBeHidden();

    await runCommand(page, "show changes");
    await expect(page.locator("#changes-modal")).toBeVisible();
  });

  test("E15: the keyboard presses it, and reduced motion stops the spinner", async ({ page }) => {
    await createChannel(page);
    await page.emulateMedia({ reducedMotion: "reduce" });
    const button = page.locator("#check-in");
    await button.focus();
    await expect(button).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(checkInLines(page)).toHaveCount(1);
    await expect(button).toHaveAttribute("aria-busy", "true");
    const animation = await button.locator(".hero-arrow-path-mini").evaluate((el) => getComputedStyle(el).animationName);
    expect(animation).toBe("none");
    await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
  });

  test.describe.serial("on Claude Code", () => {
    test("E11: a DM with a Claude Code agent checks in", async ({ page }) => {
      const name = await claudeAgent(page, "dmowner");
      await openDm(page, name);
      const button = page.locator("#check-in");
      await expect(button).toBeVisible();
      await expect(button).toHaveAttribute("title", new RegExp(`Ask ${name} where things stand`));
      await button.click();
      await expect(timeline(page).getByText(`You asked @${name} to check in`)).toHaveCount(1);
      await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
      await expect(button).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });
    });

    test("E10: the owner's engine paused with no fallback: a flash, no line", async ({ page }) => {
      const name = await claudeAgent(page, "waiter", "none");
      await openDm(page, name);
      try {
        await send(page, "[limit] start on the migration");
        await expect(timeline(page).locator('[id^="line-"]', { hasText: `@${name} hit the Claude Code usage limit and has no fallback.` })).toBeVisible({ timeout: 20_000 });
        await page.locator("#check-in").click();
        await expect(page.locator("#flash-error")).toContainText(`${name} is paused at its usage limit. Check in again when it resumes.`);
        await expect(timeline(page).getByText(`You asked @${name} to check in`)).toHaveCount(0);
        await expect(page.locator("#check-in")).toHaveAttribute("aria-busy", "false");
      } finally {
        const resume = page.locator("#resume-engine-claude_code");
        if (await resume.isVisible()) await resume.click();
      }
    });
  });
});

// Round 2: the cadence caret beside Check in (design A, frontend tech design
// v5.2 §6.2, C1–C10). Ticks never fire here (5 minutes at the least, and no
// knob); the LiveView tests drain them.
const shotsDir = path.resolve("../../.canopy/out/check-in-2");
const caret = (page: Page) => page.locator("#check-in-cadence");
const menu = (page: Page) => page.locator("#check-in-menu");
const menuItem = (page: Page, label: string) => menu(page).locator("[role=menuitemradio]", { hasText: label });
const label = (page: Page) => page.locator("#check-in-every");

// a toast's auto-dismiss clicks it, and that click light-dismisses an open popover
async function noToasts(page: Page) {
  await expect(page.locator('[phx-hook="AutoDismiss"]:visible')).toHaveCount(0, { timeout: 10_000 });
}

async function openMenu(page: Page) {
  await noToasts(page);
  await caret(page).click();
  await expect(menu(page)).toBeVisible();
}

async function pick(page: Page, choice: string) {
  await openMenu(page);
  await menuItem(page, choice).click();
  await expect(menu(page)).toBeHidden();
}

async function headerFits(page: Page) {
  await page.evaluate(() => new Promise((done) => requestAnimationFrame(() => requestAnimationFrame(done))));
  return page.evaluate(() => {
    const row = document.getElementById("channel-header-row")!;
    const name = document.getElementById("channel-name")!;
    const group = document.getElementById("check-in-group");
    const box = group && group.offsetParent ? group.getBoundingClientRect() : null;
    return {
      fits: row.scrollWidth <= row.clientWidth + 1 && (!box || box.right <= window.innerWidth + 0.5),
      name: Math.round(name.getBoundingClientRect().width),
      nameFull: name.scrollWidth <= name.clientWidth + 1,
      fit: document.getElementById("channel-header")!.dataset.fit ?? "",
      shown: Boolean(box),
    };
  });
}

test.describe("check in: cadence", () => {
  test("C1: the caret's menu sets every 15 minutes with the mouse", async ({ page }) => {
    await createChannel(page);
    await expect(caret(page)).toHaveAttribute("aria-expanded", "false");
    await openMenu(page);
    await expect(caret(page)).toHaveAttribute("aria-expanded", "true");
    await expect(menu(page).locator(".menu-heading")).toHaveText("Check in automatically");
    await expect(menu(page).locator('[aria-checked="true"]')).toHaveText(/Off/);
    await expect(menu(page)).toContainText("Skipped when nothing has changed; stops when the task is done.");

    await menuItem(page, "Every 15 minutes").click();
    await expect(menu(page)).toBeHidden();
    await expect(caret(page)).toBeFocused();
    await expect(caret(page)).toHaveAttribute("aria-expanded", "false");
    await expect(page.locator("#check-in")).toHaveText(/Check in\s*·\s*15m/);
    await expect(timeline(page).getByText("You set @backend to check in every 15 minutes")).toHaveCount(1);

    // the footer now says when
    await openMenu(page);
    await expect(menu(page).locator('[aria-checked="true"]')).toHaveText(/Every 15 minutes/);
    await expect(menu(page)).toContainText(/Next at \d\d:\d\d\./);
    await page.keyboard.press("Escape");
  });

  test("C2: the keyboard opens, moves through and closes it; the status region says what changed", async ({ page }) => {
    await createChannel(page);
    await noToasts(page);
    const c = caret(page);
    await c.focus();
    await page.keyboard.press("Enter");
    await expect(menu(page)).toBeVisible();
    await expect(menu(page)).toHaveAttribute("role", "menu");
    await expect(menu(page).locator("[role=menuitemradio]")).toHaveCount(4);
    await expect(menuItem(page, "Off")).toBeFocused();
    await expect(menuItem(page, "Off")).toHaveAttribute("aria-checked", "true");
    await page.keyboard.press("ArrowDown");
    await expect(menuItem(page, "Every 5 minutes")).toBeFocused();
    await page.keyboard.press("End");
    await expect(menuItem(page, "Every hour")).toBeFocused();
    await page.keyboard.press("Home");
    await expect(menuItem(page, "Off")).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(menu(page)).toBeHidden();
    await expect(c).toBeFocused();
    await expect(c).toHaveAttribute("aria-expanded", "false");

    await page.keyboard.press("ArrowDown");
    await expect(menu(page)).toBeVisible();
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("ArrowDown");
    await expect(menuItem(page, "Every 15 minutes")).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(menu(page)).toBeHidden();
    await expect(c).toBeFocused();
    await expect(page.locator("#check-in-cadence-status")).toHaveText("Checking in every 15 minutes");
    await expect(c).toHaveAttribute("aria-label", "Check in automatically: every 15 minutes");

    // Enter on the checked item just closes
    await page.keyboard.press("Enter");
    await expect(menuItem(page, "Every 15 minutes")).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(menu(page)).toBeHidden();
    await expect(page.locator("#flash-info")).toHaveCount(0);
  });

  test("C3: Off turns it off", async ({ page }) => {
    await createChannel(page);
    await pick(page, "Every 5 minutes");
    await expect(label(page)).toHaveText(/5m/);
    await pick(page, "Off");
    await expect(label(page)).toHaveCount(0);
    await expect(page.locator("#check-in")).toHaveText(/^\s*Check in\s*$/);
    await expect(timeline(page).getByText("You turned off @backend's scheduled check-ins")).toHaveCount(1);
  });

  test("C4: at the spend limit Check in is disabled, the caret opens, and Off works", async ({ page }) => {
    const id = await createChannel(page);
    await page.locator("#check-in").click();
    await expect(statusPosts(page)).toHaveCount(1, { timeout: 30_000 });
    await expect(page.locator("#check-in")).toHaveAttribute("aria-busy", "false", { timeout: 15_000 });

    sql(`UPDATE channels SET spend_limit = 0.0001 WHERE id = '${id}'`);
    await reload(page);
    await expect(page.locator("#check-in")).toBeDisabled();
    await expect(caret(page)).toBeEnabled();
    await pick(page, "Every 15 minutes");
    await expect(label(page)).toHaveText(/15m/);
    await expect(caret(page)).toHaveAttribute("data-paused", "Paused: at the spend limit");
    await openMenu(page);
    await expect(menu(page)).toContainText("Paused: at the spend limit.");
    await menuItem(page, "Off").click();
    await expect(label(page)).toHaveCount(0);
  });

  test("C5: HeaderFit with a cadence on at 1440, 1024 with Details, and 390", async ({ page }) => {
    await createChannel(page, uniq("a-rather-long-channel-name-for-fit"));
    await page.setViewportSize({ width: 1440, height: 900 });
    await pick(page, "Every 15 minutes");

    let m = await headerFits(page);
    expect(m.fits).toBe(true);
    await expect(page.locator("#check-in [data-hdr-label]").first()).toBeVisible();
    await expect(page.locator("#check-in")).toHaveText(/Check in\s*·\s*15m/);
    await page.screenshot({ path: `${shotsDir}/c5-1440.png` });

    await page.setViewportSize({ width: 1024, height: 768 });
    await openDetails(page);
    m = await headerFits(page);
    expect(m.fits).toBe(true);
    expect(m.nameFull || m.name >= 64).toBe(true);
    if (m.shown) {
      await expect(label(page)).toContainText("15m");
    } else {
      expect(m.fit).toContain("check-in");
      await expect(page.locator("#details-check-in-every")).toBeVisible();
      await expect(page.locator("#details-check-in-cadence-change")).toBeVisible();
    }
    test.info().annotations.push({ type: "data-fit@1024+details", description: m.fit });
    await page.screenshot({ path: `${shotsDir}/c5-1024-details.png` });

    await page.locator("#toggle-details").click();
    await page.setViewportSize({ width: 390, height: 844 });
    // the sidebar slides off into its drawer; shoot once it's gone
    await expect(page.locator('label[for="app-drawer"][aria-label="Open the menu"]').first()).toBeInViewport();
    await page.waitForFunction(() => document.getAnimations().every((a) => a.playState !== "running"));
    expect(await page.evaluate(() => document.documentElement.scrollWidth)).toBeLessThanOrEqual(390);
    m = await headerFits(page);
    expect(m.fits).toBe(true);
    expect(m.shown).toBe(true);
    await expect(page.locator("#check-in [data-hdr-label]").first()).toBeHidden();
    await expect(label(page)).toHaveText(/15m/);
    await expect(caret(page)).toBeVisible();
    await page.screenshot({ path: `${shotsDir}/c5-390.png` });

    // the menu fits on a phone too
    await openMenu(page);
    const box = (await menu(page).boundingBox())!;
    expect(box.x).toBeGreaterThanOrEqual(0);
    expect(box.x + box.width).toBeLessThanOrEqual(390);
    await page.screenshot({ path: `${shotsDir}/c5-390-menu.png` });
  });

  test("C6: Details › Automation shows the next time, and Change opens the same menu", async ({ page }) => {
    await createChannel(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await openDetails(page);
    const row = page.locator("#details-check-in-cadence");
    await expect(row).toContainText("Check in automatically");
    await expect(row).toContainText("Off");

    await noToasts(page);
    await page.locator("#details-check-in-cadence-change").click();
    await expect(menu(page)).toBeVisible();
    await menuItem(page, "Every 15 minutes").click();
    await expect(row).toContainText("Check in every 15 minutes");
    await expect(row).toContainText(/next \d\d:\d\d · backend · stops when the task is done/);
    await expect(page.locator("#details-check-in-cadence-change")).toHaveText("Change");

    const change = page.locator("#details-check-in-cadence-change");
    await expect(change).toHaveAttribute("aria-expanded", "false");
    await change.click();
    await expect(menu(page)).toBeVisible();
    await expect(change).toHaveAttribute("aria-expanded", "true");
    await expect(menu(page).locator('[aria-checked="true"]')).toBeFocused();
    await menuItem(page, "Every hour").click();
    await expect(change).toHaveAttribute("aria-expanded", "false");
    await expect(row).toContainText("Check in every hour");
    await expect(label(page)).toHaveText(/1h/);
    await expect(page.locator("#owner-badge #details-check-in-every")).toHaveText(/every 1h/);
  });

  test("C7: ⌘K sets and stops it, and \"check in\" still checks in", async ({ page }) => {
    await createChannel(page);
    await runCommand(page, "Channel: check in every 5");
    await expect(label(page)).toHaveText(/5m/);
    await runCommand(page, "Channel: stop checking in");
    await expect(label(page)).toHaveCount(0);

    await page.keyboard.press("ControlOrMeta+k");
    await expect(page.locator("#cmdk-dialog")).toBeVisible();
    await page.keyboard.type("Channel: check in");
    await expect(page.locator('#cmdk-list [role=option][aria-selected="true"]')).toHaveAttribute("data-key", "cmd:check-in");
    await page.keyboard.press("Enter");
    await expect(checkInLines(page)).toHaveCount(1);
  });

  test("C8: completing the task stops it by itself", async ({ page }) => {
    await createChannel(page);
    await pick(page, "Every 15 minutes");
    await openDetails(page);
    await page.locator("#edit-task").click();
    await page.locator('#task-form select[name="task[status]"]').selectOption("completed");
    await page.locator("#save-task").click();
    await expect(timeline(page).getByText("Scheduled check-ins stopped: the task is done")).toHaveCount(1);
    await expect(label(page)).toHaveCount(0);
    await expect(caret(page)).toHaveAttribute("data-every", "off");
  });

  test("C9: a DM has the caret; archive hides the group and Reopen brings back Off", async ({ page }) => {
    await openDm(page, "backend");
    await expect(caret(page)).toBeVisible();

    await createChannel(page);
    await pick(page, "Every 15 minutes");
    await openDetails(page);
    await page.locator("#archive-channel").click();
    await expect(page.locator("#archived-badge")).toBeVisible();
    await expect(page.locator("#check-in-group")).toHaveCount(0);
    await expect(page.locator("#details-check-in-cadence")).toHaveCount(0);
    await expect(timeline(page).getByText("Scheduled check-ins stopped: the channel was archived")).toHaveCount(1);

    await page.locator("#reopen-channel").click();
    await expect(caret(page)).toBeVisible();
    await expect(caret(page)).toHaveAttribute("data-every", "off");
    await expect(label(page)).toHaveCount(0);
  });

  test("C10: a reload keeps it", async ({ page }) => {
    await createChannel(page);
    await pick(page, "Every 15 minutes");
    await reload(page);
    await expect(page.locator("#check-in")).toHaveText(/Check in\s*·\s*15m/);
    await expect(caret(page)).toHaveAttribute("data-every", "15m");
  });

  test("C11: Off with no owner keeps focus: on the caret, or there from Details' Change", async ({ page }) => {
    const id = await createChannel(page);
    await page.setViewportSize({ width: 1440, height: 900 });
    await noToasts(page);
    await pick(page, "Every 15 minutes");
    sql(`UPDATE channels SET owner_agent_id = NULL WHERE id = '${id}'`);
    await reload(page);
    await noToasts(page);

    // the caret: Off by keyboard, and it stays focused once it's disabled
    const c = caret(page);
    await c.focus();
    await page.keyboard.press("Enter");
    await expect(menuItem(page, "Every 15 minutes")).toBeFocused();
    await page.keyboard.press("Home");
    await page.keyboard.press("Enter");
    await expect(c).toHaveAttribute("aria-disabled", "true");
    await expect(c).toBeFocused();
    // disabled, it doesn't open
    await page.keyboard.press("Enter");
    await page.keyboard.press("ArrowDown");
    await expect(menu(page)).toBeHidden();

    // Details' Change goes with Off; focus moves to the caret
    sql(`UPDATE channels SET owner_agent_id = (SELECT id FROM agents WHERE name = 'backend') WHERE id = '${id}'`);
    await reload(page);
    await noToasts(page);
    await pick(page, "Every 15 minutes");
    sql(`UPDATE channels SET owner_agent_id = NULL WHERE id = '${id}'`);
    await reload(page);
    await noToasts(page);
    await openDetails(page);
    const change = page.locator("#details-check-in-cadence-change");
    await change.focus();
    await page.keyboard.press("Enter");
    await expect(menuItem(page, "Every 15 minutes")).toBeFocused();
    await page.keyboard.press("Home");
    await page.keyboard.press("Enter");
    await expect(change).toHaveCount(0);
    await expect(page.locator("#details-check-in-cadence")).toContainText("No owner to check in");
    await expect(c).toBeFocused();
  });

  test("C12: a press on the caret dragged off doesn't swallow the next open", async ({ page }) => {
    await createChannel(page);
    await noToasts(page);
    await openMenu(page);
    const box = (await caret(page).boundingBox())!;
    await page.mouse.move(box.x + box.width / 2, box.y + box.height / 2);
    await page.mouse.down();
    await page.mouse.move(box.x + box.width / 2, box.y + 300, { steps: 4 });
    await page.mouse.up();
    await expect(menu(page)).toBeHidden();

    await caret(page).focus();
    await page.keyboard.press("Enter");
    await expect(menu(page)).toBeVisible();
    await page.keyboard.press("Escape");
    await caret(page).click();
    await expect(menu(page)).toBeVisible();
  });
});
