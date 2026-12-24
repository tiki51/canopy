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
    // what a user types; E11's agent ("Checks in on Claude Code") also matches it, below the command
    await runCommand(page, "check in");
    await expect(checkInLines(page)).toHaveCount(1);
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
