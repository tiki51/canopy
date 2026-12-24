import { test, expect, Page } from "@playwright/test";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import path from "node:path";
import { createChannel, gotoLive, openDetails, reload, send, timeline, uniq } from "./helpers";

// Screenshots of the personal assistant for review (PA test plan §5): each
// shot in light and dark, at 1440×900 and 390×844. Opt-in so the normal suite
// stays fast:  PA_SHOTS=1 npx playwright test assistant-shots
// Writes Sxx-name-{light,dark}.png to PA_SHOTS_DIR (default test-results/assistant-shots).

const enabled = process.env.PA_SHOTS === "1";
const dir = process.env.PA_SHOTS_DIR || path.resolve("test-results/assistant-shots");
const db = process.env.CANOPY_DB || path.resolve("../canopy_e2e.db");
const sql = (q: string) => execFileSync("sqlite3", ["-cmd", ".timeout 5000", db, q], { encoding: "utf8" }).trim();

async function theme(page: Page, name: "light" | "dark") {
  await page.evaluate((t) => {
    localStorage.setItem("phx:theme", t);
    document.documentElement.setAttribute("data-theme", t);
    document.documentElement.setAttribute("data-theme-source", "user");
  }, name);
}

async function shot(page: Page, name: string, opts: Record<string, unknown> = {}) {
  for (const t of ["light", "dark"] as const) {
    await theme(page, t);
    await page.waitForTimeout(250);
    await page.screenshot({ path: `${dir}/${name}-${t}.png`, animations: "disabled", ...opts });
  }
  await theme(page, "light");
}

async function el(page: Page, selector: string, name: string, pad = 8) {
  const box = (await page.locator(selector).first().boundingBox())!;
  const vp = page.viewportSize()!;
  const x = Math.max(0, box.x - pad), y = Math.max(0, box.y - pad);
  await shot(page, name, {
    clip: { x, y, width: Math.min(vp.width - x, box.width + 2 * pad), height: Math.min(vp.height - y, box.height + 2 * pad) },
  });
}

async function bubbleShot(page: Page, name: string) {
  const vp = page.viewportSize()!;
  await shot(page, name, { clip: { x: vp.width - 120, y: vp.height - 100, width: 120, height: 100 } });
}

async function createClaudeAgent(page: Page): Promise<string> {
  const name = uniq("helper").replace(/[^a-z0-9-]/g, "");
  await gotoLive(page, "/agents/new");
  await page.getByLabel("Name (slug, used as @name)").fill(name);
  await page.getByLabel("Display name").fill("Helper");
  await page.getByLabel("Role (one line)").fill("Raises asks");
  await page.locator("#agent-engine-select").selectOption("claude_code");
  await page.locator("#claude-model").selectOption({ index: 1 });
  await page.locator("#claude-effort").selectOption("low");
  await page.locator("#save-agent").click();
  await expect(page).toHaveURL(/\/agents\/agt_/);
  return name;
}

const win = (page: Page) => page.locator("#pa-window");
async function openPA(page: Page) {
  if (await win(page).isVisible()) return;
  await page.locator("#pa-bubble").click();
  await expect(win(page)).toBeVisible();
}
async function closePA(page: Page) {
  if (await win(page).isVisible()) await page.locator("#pa-close").click();
  await expect(win(page)).toBeHidden();
}
async function paSend(page: Page, text: string) {
  const input = page.locator("#pa-input");
  await input.fill(text);
  await expect(async () => {
    if ((await input.inputValue()) !== "") await input.press("Enter");
    await expect(page.locator('#pa-stream [data-from="user"]').filter({ hasText: text })).toBeVisible({ timeout: 2_000 });
  }).toPass({ timeout: 15_000 });
}
async function idle(page: Page) {
  await expect(page.locator("#pa-activity")).toHaveCount(0, { timeout: 60_000 });
}
async function assistantRow(page: Page) {
  await openDetails(page);
  if (!(await page.locator("#pa-mode-form").isVisible())) await page.locator("#edit-assistant").click();
  await expect(page.locator("#pa-mode-form")).toBeVisible();
}
async function setMode(page: Page, mode: "off" | "safe" | "all") {
  await assistantRow(page);
  await page.locator(`#pa-mode-${mode}`).click();
  await expect(page.locator(`#pa-mode-${mode}`)).toBeChecked();
}

// Details scrolled to its end: the last row must finish above the bubble.
async function detailsFoot(page: Page, name: string) {
  const body = page.locator("#details-body");
  await body.evaluate((b) => (b.scrollTop = b.scrollHeight));
  await page.waitForTimeout(200);
  const gap = await page.evaluate(() => {
    const b = document.querySelector("#details-body")!;
    let last = b.lastElementChild as HTMLElement;
    while (last && last.getBoundingClientRect().height === 0) last = last.previousElementSibling as HTMLElement;
    return document.querySelector("#pa-bubble")!.getBoundingClientRect().top - last.getBoundingClientRect().bottom;
  });
  fs.appendFileSync(`${dir}/measurements.txt`, `${name}: last Details row ends ${gap.toFixed(0)}px above the bubble\n`);
  expect(gap).toBeGreaterThan(0);
  await shot(page, name);
}

test.describe.configure({ mode: "serial" });
test.skip(!enabled, "set PA_SHOTS=1 to capture");
test.beforeAll(() => fs.mkdirSync(dir, { recursive: true }));

test.describe("PA screenshots, desktop", () => {
  test.use({ viewport: { width: 1440, height: 900 } });
  test.setTimeout(480_000);

  test("desktop shots", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    const reports = uniq("reports-csv");
    await createChannel(page, reports);
    const doomed = uniq("old-drafts");
    await createChannel(page, doomed);
    const safeName = uniq("release-notes");
    const safeId = await createChannel(page, safeName);
    await page.locator("#composer-input").click();

    // S-01 idle bubble over a channel, and its ring up close
    await shot(page, "S01-channel-bubble-idle");
    await bubbleShot(page, "S02e-bubble-idle-ring");

    // S-03 empty state
    await openPA(page);
    await page.locator("#pa-new").click();
    await expect(page.locator("#pa-empty")).toBeVisible();
    await shot(page, "S03-window-empty");

    // S-04 conversation, with the activity line during a turn
    await paSend(page, "What's going on in this channel?");
    await expect(page.locator("#pa-activity")).toBeVisible();
    await shot(page, "S04-window-working");
    await idle(page);
    await paSend(page, `move #${reports} to Reports`);
    await idle(page);
    // S-06 receipt
    await expect(page.locator('[id^="pa-receipt-"]').last()).toBeVisible();
    await shot(page, "S06-window-receipt");

    // S-07 confirm cards: pending, cancelled, confirmed, failed, expired
    await page.locator("#pa-new").click();
    await paSend(page, `archive #${doomed}`);
    await idle(page);
    await expect(page.locator('[id^="pa-confirm-"][data-status="pending"]')).toHaveCount(1);
    await shot(page, "S07a-confirm-pending");
    await page.locator('[id^="pa-confirm-no-"]').last().click();
    await expect(page.locator('[id^="pa-confirm-"][data-status="cancelled"]')).toHaveCount(1);
    await paSend(page, `archive #${doomed} now`);
    await expect(page.locator('[id^="pa-confirm-"][data-status="pending"]')).toHaveCount(1, { timeout: 60_000 });
    await idle(page);
    await paSend(page, `archive #${doomed} again`);
    await expect(page.locator('[id^="pa-confirm-"][data-status="pending"]')).toHaveCount(2, { timeout: 60_000 });
    await idle(page);
    await page.locator('[id^="pa-confirm-"][data-status="pending"] [id^="pa-confirm-yes-"]').first().click();
    await expect(page.locator('[id^="pa-confirm-"][data-status="confirmed"]')).toHaveCount(1);
    await idle(page);
    await page.locator('[id^="pa-confirm-"][data-status="pending"] [id^="pa-confirm-yes-"]').first().click();
    await expect(page.locator('[id^="pa-confirm-"][data-status="failed"]')).toHaveCount(1);
    await idle(page);
    await shot(page, "S07b-confirm-cancelled-confirmed-failed");
    // expired: a pending card made 25 h old
    await paSend(page, `archive #${reports}`);
    await idle(page);
    const pending = page.locator('[id^="pa-confirm-"][data-status="pending"]');
    await expect(pending).toHaveCount(1, { timeout: 60_000 });
    const acf = (await pending.getAttribute("id"))!.replace("pa-confirm-", "");
    sql(`update assistant_confirmations set inserted_at = strftime('%Y-%m-%dT%H:%M:%f000Z', 'now', '-25 hours') where id = '${acf}'`);
    await page.locator(`#pa-confirm-yes-${acf}`).click();
    await expect(page.locator(`#pa-confirm-${acf}`)).toHaveAttribute("data-status", "expired");
    await shot(page, "S07c-confirm-expired");

    // S-05 switcher
    await page.locator("#pa-title").click();
    await expect(page.locator("#pa-switcher")).toBeVisible();
    await shot(page, "S05-window-switcher");
    // S-05b the receipt's preview ("Moved #x to **Reports**.") reads as plain text
    await expect(page.locator("#pa-switcher")).toContainText(`Moved #${reports} to Reports.`);
    expect(await page.locator("#pa-switcher").innerText()).not.toContain("**");
    await el(page, "#pa-switcher", "S05b-switcher-plain-preview");
    await page.keyboard.press("Escape");

    // S-02 bubble states: unread, working, tucked (held further down). The fake's
    // chat turn lasts under a second, so the working ring is caught in one theme
    // per turn, set before the send.
    const vp = page.viewportSize()!;
    for (const t of ["dark", "light"] as const) {
      await openPA(page);
      await page.locator("#pa-new").click();
      await theme(page, t);
      await page.locator("#pa-input").fill("Which channels are busiest?");
      await page.locator("#pa-input").press("Enter");
      await closePA(page);
      await expect(page.locator('#pa-bubble[data-working="true"]')).toBeVisible();
      await page.screenshot({ path: `${dir}/S02a-bubble-working-${t}.png`, clip: { x: vp.width - 120, y: vp.height - 100, width: 120, height: 100 } });
      await expect(page.locator('#pa-bubble[data-working="false"]')).toBeVisible({ timeout: 60_000 });
    }
    await expect(page.locator("#pa-unread")).toBeVisible({ timeout: 60_000 });
    await bubbleShot(page, "S02b-bubble-unread");

    // S-09 Details: Off, Safe with decisions; S-11 footers; S-12 thread
    await gotoLive(page, `/channels/${safeId}`);
    await openDetails(page);
    await shot(page, "S09a-details-assistant-off");
    await setMode(page, "safe");
    await send(page, `@${helper} ask me to sign off on using port 4100 for the docs? [pa:answer]`);
    await expect(timeline(page).locator("[data-answered-footer]").first()).toBeVisible({ timeout: 60_000 });
    await send(page, `@${helper} ask me to sign off on publishing the notes? [pa:hold]`);
    await expect(page.locator("#pa-held")).toBeVisible({ timeout: 60_000 });
    await bubbleShot(page, "S02c-bubble-held");
    await send(page, `@${helper} post "@you which port should I use? [pa:answer]"`);
    await expect(timeline(page).locator("article", { hasText: "which port should I use?" }).getByText("1 reply")).toBeVisible({ timeout: 60_000 });
    await reload(page);
    await assistantRow(page);
    await expect(page.locator("#pa-decisions li")).toHaveCount(3);
    await shot(page, "S09b-details-assistant-safe-log");
    await el(page, '#details-body [data-section="assistant"]', "S21a-details-assistant-block", 4);
    await detailsFoot(page, "S20a-details-foot-bubble");
    // S-13 member list
    await el(page, "#details-panel", "S13a-details-members-and-assistant", 0);

    const footer = timeline(page).locator("[data-answered-footer]").first();
    await footer.locator('[id$="-why"]').click();
    await expect(footer.locator('[id$="-reason"]')).toBeVisible();
    await footer.scrollIntoViewIfNeeded();
    await shot(page, "S11-feed-answered-footer");

    await timeline(page).locator("article", { hasText: "which port should I use?" }).getByText("1 reply").click();
    await expect(page.locator("#thread-panel [data-answered-footer]")).toBeVisible();
    await shot(page, "S12-thread-escalation-reply");

    // S-13 add-member picker (the <select> lists "@pa (assistant)")
    const other = await createChannel(page, uniq("no-pa"));
    await openDetails(page);
    const opts = await page.locator("#details-panel select option").allTextContents();
    fs.writeFileSync(`${dir}/S13b-add-member-options.txt`, opts.join("\n"));

    // S-09c / S-10: All mode with a rejected sign-off and the header chip
    await gotoLive(page, `/channels/${other}`);
    await setMode(page, "all");
    await send(page, `@${helper} ask me to sign off on the risky migration? [pa:reject]`);
    await expect(page.locator("#pa-decisions li").first()).toContainText("Rejected", { timeout: 60_000 });
    await shot(page, "S09c-details-assistant-all-rejected");
    await page.locator("#toggle-details").click();
    await expect(page.locator("#pa-all-chip")).toBeVisible();
    await el(page, "#channel-header", "S10a-header-pa-all-chip", 0);

    // S-18 the PA's own post in the feed carries the parrot, not a letter
    const handle = sql(`select name from agents where kind = 'assistant'`);
    await send(page, `@${handle} archive #${reports} for me please`);
    const paPost = timeline(page).locator("article", { hasText: "press ⌘J and ask me there" }).last();
    await expect(paPost).toBeVisible({ timeout: 60_000 });
    await el(page, `#${(await paPost.getAttribute("id"))!}`, "S18-feed-pa-avatar");

    // S-19 the chip names the Settings section on screen
    await gotoLive(page, "/settings");
    await page.locator("#codex-panel").evaluate((p) => p.scrollIntoView({ block: "start" }));
    await openPA(page);
    await expect(page.locator("#pa-chip")).toContainText("Settings › Codex", { timeout: 10_000 });
    await shot(page, "S19-settings-chip");
    await closePA(page);

    // S-14 agents list and the PA's page
    await gotoLive(page, "/agents");
    await shot(page, "S14a-agents-list");
    const paId = sql(`select id from agents where kind = 'assistant'`);
    await gotoLive(page, `/agents/${paId}`);
    await shot(page, "S14b-pa-agent-page");

    // S-15 ⌘K
    await page.keyboard.press("ControlOrMeta+k");
    await expect(page.locator("#cmdk-dialog")).toBeVisible();
    await page.keyboard.type("busiest");
    await expect(page.locator("#cmdk-dialog")).toContainText("Assistant");
    await shot(page, "S15-cmdk-assistant");
    await page.keyboard.press("Escape");

    // S-16 Search
    await gotoLive(page, "/search?q=busiest");
    await expect(page.locator("main")).toContainText("Assistant");
    await shot(page, "S16-search-assistant");

    // S-02d tucked
    await gotoLive(page, `/channels/${safeId}`);
    await openPA(page);
    await page.locator("#pa-menu").click();
    await page.locator("#pa-tuck").click();
    await expect(page.locator(".pa-tuck-label")).toBeVisible();
    await bubbleShot(page, "S02d-bubble-tucked");
    await page.keyboard.press("ControlOrMeta+j");
    await expect(win(page)).toBeVisible();
    await closePA(page);
  });
});

test.describe("PA screenshots, phone", () => {
  test.use({ hasTouch: true, isMobile: true, viewport: { width: 390, height: 844 } });
  test.setTimeout(180_000);

  test("phone shots", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    const doomed = uniq("old");
    await createChannel(page, doomed);
    const id = await createChannel(page, uniq("phone"));
    // S-17g the "Created" toast, opened over: a full-width banner under the window header
    await openPA(page);
    await expect(page.locator("#flash-info")).toBeVisible();
    await shot(page, "S17g-phone-toast-banner"); // the toast leaves after 4 s
    await closePA(page);
    await expect(page.locator("#flash-info")).toBeHidden({ timeout: 10_000 });
    await shot(page, "S17a-phone-channel-bubble");
    await bubbleShot(page, "S17h-phone-bubble-ring");
    await openPA(page);
    await page.locator("#pa-new").click();
    await shot(page, "S17b-phone-window-empty");
    await paSend(page, `archive #${doomed}`);
    await idle(page);
    await expect(page.locator('[id^="pa-confirm-"][data-status="pending"]')).toHaveCount(1);
    await shot(page, "S17c-phone-confirm-card");
    await page.locator("#pa-title").click();
    await expect(page.locator("#pa-switcher")).toBeVisible();
    await shot(page, "S17d-phone-switcher");
    await page.keyboard.press("Escape");
    await closePA(page);

    // S-17i a "Created" toast over an open chat pushes the chat down, then lets it back
    await createChannel(page, uniq("toast"));
    await openPA(page);
    const toast = page.locator("#flash-info");
    await expect(toast).toBeVisible();
    await expect(page.locator('[id^="pa-confirm-"]').first()).toBeVisible();
    const toastBottom = (await toast.boundingBox())!;
    const scrollTop = (await page.locator("#pa-scroll").boundingBox())!.y;
    fs.appendFileSync(`${dir}/measurements.txt`, `S17i: toast ends at ${(toastBottom.y + toastBottom.height).toFixed(0)}px, chat starts at ${scrollTop.toFixed(0)}px\n`);
    expect(scrollTop).toBeGreaterThanOrEqual(toastBottom.y + toastBottom.height);
    await shot(page, "S17i-phone-toast-chat-open");
    await expect(toast).toBeHidden({ timeout: 10_000 });
    await expect(async () => expect((await page.locator("#pa-scroll").boundingBox())!.y).toBeLessThan(scrollTop)).toPass();
    await shot(page, "S17j-phone-chat-after-toast");
    await closePA(page);
    await gotoLive(page, `/channels/${id}`);

    await setMode(page, "all");
    await page.locator("#details-panel-back").click();
    await expect(page.locator("#details-panel")).toBeHidden();
    await send(page, `@${helper} ask me to sign off on the phone layout? [pa:answer]`);
    await expect(timeline(page).locator("[data-answered-footer]").first()).toBeVisible({ timeout: 60_000 });
    await shot(page, "S17f-phone-feed-footer");
    await assistantRow(page);
    await expect(page.locator("#pa-decisions li").first()).toBeVisible({ timeout: 60_000 });
    await shot(page, "S17e-phone-details-assistant");
    await el(page, '#details-body [data-section="assistant"]', "S21b-phone-details-assistant-block", 4);
    await detailsFoot(page, "S20b-phone-details-foot-bubble");
    await gotoLive(page, `/channels/${id}`);
    await expect(page.locator("#pa-all-chip")).toBeAttached();
    await shot(page, "S10b-phone-header-all-chip");
  });
});
