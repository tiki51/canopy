import { test, expect, Page } from "@playwright/test";
import { execFileSync } from "node:child_process";
import path from "node:path";
import { createChannel, gotoLive, openDetails, reload, send, timeline, uniq } from "./helpers";

// The personal assistant end to end (PA test plan §4, E2E-01…16). The PA runs
// on the fake Claude Code (e2e/fake-claude/claude.mjs paTurn); a Claude Code
// helper agent raises asks on cue, with a [pa:answer|hold|noop|reject] token
// saying what the PA decides.

const db = process.env.CANOPY_DB || path.resolve("../canopy_e2e.db");
const sql = (q: string) => execFileSync("sqlite3", ["-cmd", ".timeout 5000", db, q], { encoding: "utf8" }).trim();

async function createClaudeAgent(page: Page): Promise<string> {
  const name = uniq("helper").replace(/[^a-z0-9-]/g, "");
  await gotoLive(page, "/agents/new");
  await page.getByLabel("Name (slug, used as @name)").fill(name);
  await page.getByLabel("Display name").fill("Helper");
  await page.getByLabel("Role (one line)").fill("Raises asks for the PA specs");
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

async function paSend(page: Page, text: string) {
  const input = page.locator("#pa-input");
  await input.fill(text);
  await expect(async () => {
    if ((await input.inputValue()) !== "") await input.press("Enter");
    await expect(page.locator('#pa-stream [data-from="user"]').filter({ hasText: text })).toBeVisible({ timeout: 2_000 });
  }).toPass({ timeout: 15_000 });
}

async function newSession(page: Page) {
  await openPA(page);
  await page.locator("#pa-new").click();
  await expect(page.locator("#pa-empty")).toBeVisible();
}

async function setMode(page: Page, mode: "off" | "safe" | "all") {
  await openDetails(page);
  if (!(await page.locator("#pa-mode-form").isVisible())) await page.locator("#edit-assistant").click();
  await page.locator(`#pa-mode-${mode}`).click();
  await expect(page.locator(`#pa-mode-${mode}`)).toBeChecked();
}

test.describe("personal assistant", () => {
  test.use({ viewport: { width: 1440, height: 900 } });

  test("E2E-01/02/03 window, chip, persistence across navigation and reload", async ({ page }) => {
    const name = uniq("pachan");
    await createChannel(page, name);
    await page.locator("#pa-bubble").click();
    await expect(win(page)).toBeVisible();
    const box = (await win(page).boundingBox())!;
    expect(Math.round(box.width)).toBe(400);
    expect(Math.round(box.height)).toBe(640);
    expect(Math.round(box.x + box.width)).toBe(1440 - 16);
    await expect(page.locator("#pa-input")).toBeFocused();
    await expect(page.locator("#pa-chip")).toContainText(`#${name}`);
    await expect(page.locator("#pa-chip")).toContainText(/task, \d+ agents?, last 20 messages/);

    await page.locator("#pa-new").click();
    await paSend(page, "hello there");
    await expect(page.locator('#pa-stream [data-from="pa"]').last()).toContainText("Here's what I found");

    // draft and stream survive navigation; the chip follows the screen
    await page.locator("#pa-input").fill("half typed");
    await page.locator('a[href="/agents"]').first().click();
    await expect(page).toHaveURL(/\/agents$/);
    await expect(win(page)).toBeVisible();
    await expect(page.locator("#pa-input")).toHaveValue("half typed");
    await expect(page.locator("#pa-stream")).toContainText("hello there");
    await expect(page.locator("#pa-chip")).not.toContainText(`#${name}`);
    await page.locator('a[href="/playbooks"]').first().click();
    await expect(page).toHaveURL(/\/playbooks$/);
    await expect(page.locator("#pa-input")).toHaveValue("half typed");
    await expect(page.locator("#pa-chip")).toContainText(/playbook/i);

    await reload(page);
    await expect(win(page)).toBeVisible();
    await expect(page.locator("#pa-stream")).toContainText("hello there");
  });

  test("E2E-04/05 sessions switcher, chip removal sends no screen", async ({ page }) => {
    await createChannel(page);
    await newSession(page);
    const first = uniq("first");
    await paSend(page, first);
    await expect(page.locator('#pa-stream [data-from="pa"]').last()).toBeVisible();

    await newSession(page);
    await page.locator("#pa-chip-drop").click();
    await expect(page.locator("#pa-chip")).toBeHidden();
    const bare = uniq("bare");
    await paSend(page, bare);
    await expect(page.locator('#pa-stream [data-from="pa"]').last()).toBeVisible();

    // stored payloads: the first carries a screen, the bare one none
    const payload = (body: string) =>
      sql(`select e.payload from timeline_events e join messages m on m.id = e.ref_id where e.event_type = 'message' and m.body = '${body}'`);
    expect(JSON.parse(payload(first))).toHaveProperty("screen");
    expect(JSON.parse(payload(bare))).not.toHaveProperty("screen");

    await page.locator("#pa-title").click();
    await expect(page.locator("#pa-switcher")).toBeVisible();
    await expect(page.locator("#pa-sessions")).toContainText("Today");
    await expect(page.locator("#pa-sessions")).toContainText(first);
    await expect(page.locator("#pa-sessions")).toContainText(bare);
    await page.locator("#pa-switcher-q").fill(first);
    await expect(page.locator('#pa-sessions [role="option"]')).toHaveCount(1);
    await page.locator('#pa-sessions [role="option"]').click();
    await expect(page.locator("#pa-stream")).toContainText(first);
    await expect(page.locator("#pa-stream")).not.toContainText(bare);
  });

  test("E2E-06/07 receipts and confirm card", async ({ page }) => {
    const target = uniq("tomove");
    await createChannel(page, target);
    await newSession(page);
    await paSend(page, `move #${target} to Reports`);
    const receipt = page.locator('[id^="pa-receipt-"]').last();
    await expect(receipt).toBeVisible();
    await expect.poll(() => receipt.locator('[id^="pa-change-"]').count(), { timeout: 15_000 }).toBeGreaterThanOrEqual(2);
    await expect(page.locator("#pa-title")).toContainText(`Move #${target} to Reports`);
    await expect(page.locator("#sidebar-projects")).toContainText("Reports");

    const doomed = uniq("doomed");
    await createChannel(page, doomed);
    await openPA(page);
    await paSend(page, `archive #${doomed}`);
    let card = page.locator('[id^="pa-confirm-"][data-status]').last();
    await expect(card).toHaveAttribute("data-status", "pending");
    await card.locator('[id^="pa-confirm-no-"]').click();
    await expect(card.locator('[id^="pa-confirm-outcome-"]')).toContainText("Cancelled");
    expect(sql(`select status = 'open' from channels where name = '${doomed}'`)).toBe("1");

    await paSend(page, `archive #${doomed} please`);
    card = page.locator('[id^="pa-confirm-"][data-status="pending"]').last();
    await expect(card).toBeVisible();
    await card.locator('[id^="pa-confirm-yes-"]').click();
    await expect(page.locator('[id^="pa-confirm-outcome-"]').last()).toContainText("Done");
    // the PA is woken after the confirm (the fake's reply text can't be checked: its
    // "The user confirmed" branch is unreachable from paTurn)
    await expect(page.locator('[id^="pa-receipt-"]').last()).toContainText(`Archived #${doomed}`);
    expect(sql(`select status = 'archived' from channels where name = '${doomed}'`)).toBe("1");
  });

  test("E2E-08 Safe answers a question, footer and log", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    await createChannel(page);
    await setMode(page, "safe");
    await reload(page);
    await openDetails(page);
    if (!(await page.locator("#pa-mode-form").isVisible())) await page.locator("#edit-assistant").click();
    await expect(page.locator("#pa-mode-safe")).toBeChecked();
    await expect(page.locator("#details-panel")).toContainText("ASSISTANT");
    await expect(page.locator("#details-panel")).toContainText("added by you");

    await send(page, `@${helper} ask me which port should the server use? [pa:answer]`);
    const footer = timeline(page).locator("[data-answered-footer]").first();
    await expect(footer).toBeVisible({ timeout: 30_000 });
    await footer.locator('[id$="-why"]').click();
    await expect(footer.locator('[id$="-reason"]')).toContainText("The brief says to use port 4100.");
    await footer.locator('[id$="-log"]').click();
    const row = page.locator('#pa-decisions [data-outcome="answered"]').first();
    await expect(row).toBeVisible();
    await expect(row).toBeInViewport();
    await expect(page.locator("#pa-mode-value")).toContainText(/Safe · 1 decision/);
  });

  test("E2E-08b Safe answers a sign-off: footer, why, See the log", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    await createChannel(page);
    await setMode(page, "safe");
    await send(page, `@${helper} ask me to sign off on the docs port change? [pa:answer]`);
    const footer = timeline(page).locator("[data-answered-footer]").first();
    await expect(footer).toBeVisible({ timeout: 30_000 });
    await footer.locator('[id$="-why"]').click();
    await expect(footer.locator('[id$="-reason"]')).toContainText("The brief says to use port 4100.");
    await footer.locator('[id$="-log"]').click();
    const row = page.locator('#pa-decisions [data-outcome="answered"]').first();
    await expect(row).toBeVisible();
    await expect(row).toBeInViewport();
    await expect(row).toContainText("Accepted");
  });

  test("E2E-09 Safe holds, amber badge clears when the user answers", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    await createChannel(page);
    await setMode(page, "safe");
    await send(page, `@${helper} ask me to sign off on shipping v2? [pa:hold]`);
    const so = page.locator('section[id^="signoff-so_"]').first();
    await expect(so).toBeVisible({ timeout: 30_000 });
    await expect(page.locator("#pa-held")).toBeVisible({ timeout: 30_000 });
    await expect(page.locator('#pa-decisions [data-outcome="held"]').first()).toContainText("Left for you");
    const held = async () => Number(((await page.locator("#pa-held").getAttribute("title").catch(() => null)) || "0").split(" ")[0]);
    const before = await held();
    expect(before).toBeGreaterThan(0);
    await so.locator('[id$="-accept"]').first().click();
    await expect(so).toBeHidden();
    await expect.poll(held, { timeout: 10_000 }).toBe(before - 1);
  });

  test("E2E-10 escalation answered in a thread; loop guard", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    await createChannel(page);
    await setMode(page, "safe");
    await send(page, `@${helper} post "@you which port should I use? [pa:answer]"`);
    // the PA's reply is a thread reply under the helper's post
    const post = timeline(page).locator("article", { hasText: "which port should I use?" }).first();
    await expect(post).toBeVisible({ timeout: 30_000 });
    await expect(async () => {
      expect(sql(`select count(*) from messages where thread_id is not null and body like '%Port 4100%'`)).not.toBe("0");
    }).toPass({ timeout: 30_000 });
    const root = sql(`select thread_id from messages where body like '%Port 4100%' order by inserted_at desc limit 1`);
    await gotoLive(page, `${new URL(page.url()).pathname}?thread=${root}`);
    const thread = page.locator("#thread-panel");
    await expect(thread).toContainText("Port 4100, per the brief.");
    await expect(thread.locator("[data-answered-footer]")).toBeVisible();
  });

  test("E2E-11 All mode: header chip, reject is logged as Rejected", async ({ page }) => {
    const helper = await createClaudeAgent(page);
    await createChannel(page);
    await setMode(page, "all");
    await expect(page.locator("#edit-assistant .text-warning")).not.toHaveCount(0);
    await page.locator("#toggle-details").click();
    await expect(page.locator("#pa-all-chip")).toBeVisible();
    await page.locator("#pa-all-chip").click();
    await expect(page.locator("#pa-mode-form")).toBeVisible();
    await send(page, `@${helper} ask me to sign off on the risky migration? [pa:reject]`);
    const row = page.locator("#pa-decisions li").first();
    await expect(row).toContainText("Rejected", { timeout: 30_000 });
  });

  test("E2E-12 ⌘K and Search open a session", async ({ page }) => {
    await createChannel(page);
    await newSession(page);
    const word = uniq("zebra");
    await paSend(page, `remember ${word}`);
    await expect(page.locator('#pa-stream [data-from="pa"]').last()).toBeVisible();
    await page.locator("#pa-close").click();
    await expect(win(page)).toBeHidden();

    await page.keyboard.press("ControlOrMeta+k");
    const palette = page.locator("#cmdk-dialog");
    await expect(palette).toBeVisible();
    await page.keyboard.type(word);
    await expect(palette).toContainText("Assistant");
    await palette.getByText(`remember ${word}`).first().click();
    await expect(win(page)).toBeVisible();
    await expect(page.locator("#pa-stream")).toContainText(word);
    await page.locator("#pa-close").click();

    await gotoLive(page, `/search?q=${word}`);
    const hit = page.getByRole("option").filter({ hasText: word }).filter({ hasText: "Assistant" }).first();
    await expect(hit).toBeVisible();
    await expect(page.locator(`a[href*="/channels/"]`).filter({ hasText: word })).toHaveCount(0);
    await hit.click();
    await expect(win(page)).toBeVisible();
  });

  test("E2E-13 ⌘J, tuck, Esc order", async ({ page }) => {
    await createChannel(page);
    await page.locator("#composer-input").click();
    await page.keyboard.press("ControlOrMeta+j");
    await expect(win(page)).toBeVisible();
    await page.keyboard.press("ControlOrMeta+j");
    await expect(win(page)).toBeHidden();

    await openPA(page);
    await page.locator("#pa-title").click();
    await expect(page.locator("#pa-switcher")).toBeVisible();
    await page.keyboard.press("Escape");
    await expect(page.locator("#pa-switcher")).toBeHidden();
    await expect(win(page)).toBeVisible();
    await page.locator("#pa-input").focus();
    await page.keyboard.press("Escape");
    await expect(win(page)).toBeHidden();
    await expect(page.locator("#pa-bubble")).toBeFocused();

    await openPA(page);
    await page.locator("#pa-menu").click();
    await page.locator("#pa-tuck").click();
    await expect(win(page)).toBeHidden();
    await expect(page.locator(".pa-tuck-label")).toBeVisible();
    await reload(page);
    await expect(page.locator(".pa-tuck-label")).toBeVisible();
    await page.keyboard.press("ControlOrMeta+j");
    await expect(win(page)).toBeVisible();
    await expect(page.locator(".pa-tuck-label")).toBeHidden();
  });

  test("E2E-14 /dm/<pa> opens the bubble; E2E-16 a mention can't change things", async ({ page }) => {
    const paId = sql(`select id from agents where kind = 'assistant'`);
    const handle = sql(`select name from agents where kind = 'assistant'`);
    const ch = await createChannel(page);
    await page.goto(`/dm/${paId}`);
    await expect(page.locator("[data-phx-main].phx-connected")).toBeAttached();
    await expect(win(page)).toBeVisible();
    await page.locator("#pa-close").click();

    const victim = uniq("victim");
    await createChannel(page, victim);
    await gotoLive(page, `/channels/${ch}`);
    await send(page, `@${handle} archive #${victim} for me please`);
    await expect(timeline(page)).toContainText("press ⌘J and ask me there", { timeout: 30_000 });
    expect(sql(`select status = 'open' from channels where name = '${victim}'`)).toBe("1");
  });

  test("E2E-17 an agent can't add the PA: its tool call is refused, the members are unchanged", async ({ page, request }) => {
    const paId = sql(`select id from agents where kind = 'assistant'`);
    const handle = sql(`select name from agents where kind = 'assistant'`);
    const helper = await createClaudeAgent(page);
    const ch = await createChannel(page);
    await openDetails(page);
    // the New channel form preselects the PA; take it out first
    await page.locator("#edit-members").click();
    await page.locator(`#remove-member-${paId}`).click();
    await page.locator("#edit-members").click();
    await expect.poll(() => sql(`select count(*) from channel_agents where channel_id = '${ch}' and agent_id = '${paId}'`)).toBe("0");

    // one turn so the helper has a session in this channel, and its own MCP token
    await send(page, `@${helper} hello`);
    await expect(timeline(page)).toContainText("Acknowledged", { timeout: 30_000 });
    const token = sql(
      `select s.mcp_token from agent_sessions s join agents a on a.id = s.agent_id where a.name = '${helper}' and s.channel_id = '${ch}' and s.mcp_token is not null limit 1`,
    );
    expect(token).not.toBe("");

    // the call the helper's engine would make, with the helper's identity
    const headers: Record<string, string> = { authorization: `Bearer ${token}`, "content-type": "application/json", accept: "application/json, text/event-stream" };
    const rpc = async (id: number | undefined, method: string, params: object) => {
      const res = await request.post("/mcp", { headers, data: { jsonrpc: "2.0", method, params, ...(id === undefined ? {} : { id }) } });
      const sid = res.headers()["mcp-session-id"];
      if (sid) headers["mcp-session-id"] = sid;
      const text = await res.text();
      const lines = text.split("\n").filter((l) => l.startsWith("data:"));
      const messages = lines.length ? lines.map((l) => JSON.parse(l.slice(5))) : text.trim() ? [JSON.parse(text)] : [];
      return messages.find((m: any) => m.id === id);
    };
    await rpc(1, "initialize", { protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "e2e-17", version: "0" } });
    await rpc(undefined, "notifications/initialized", {});
    const reply = await rpc(2, "tools/call", { name: "channel_add_members", arguments: { channel: ch, agents: `@${handle}` } });
    const text = (reply?.result?.content || []).map((c: any) => c.text || "").join("\n");
    expect(reply?.error?.message || (reply?.result?.isError ? text : null)).toMatch(/can only be added by the user/);

    expect(sql(`select count(*) from channel_agents where channel_id = '${ch}' and agent_id = '${paId}'`)).toBe("0");
    await reload(page);
    await openDetails(page);
    await expect(page.locator("#members")).not.toContainText(`@${handle}`);
  });
});

test.describe("personal assistant at phone width", () => {
  test.use({ hasTouch: true, isMobile: true, viewport: { width: 390, height: 844 } });

  test("E2E-15 the window fills the screen and closes back to the bubble", async ({ page }) => {
    await createChannel(page);
    await expect(page.locator("#pa-bubble")).toBeVisible();
    await page.locator("#pa-bubble").click();
    await expect(win(page)).toBeVisible();
    const box = (await win(page).boundingBox())!;
    expect(Math.round(box.width)).toBe(390);
    expect(Math.round(box.height)).toBe(844);
    await expect(page.locator("#pa-bubble")).toBeHidden();
    await page.locator("#pa-close").click();
    await expect(win(page)).toBeHidden();
    await expect(page.locator("#pa-bubble")).toBeVisible();
    // the bubble doesn't cover Send
    const bubble = (await page.locator("#pa-bubble").boundingBox())!;
    const sendBtn = (await page.locator('[id$="-send"].btn-primary').first().boundingBox())!;
    const overlap = !(bubble.x > sendBtn.x + sendBtn.width || bubble.x + bubble.width < sendBtn.x || bubble.y > sendBtn.y + sendBtn.height || bubble.y + bubble.height < sendBtn.y);
    expect(overlap).toBe(false);
  });

  test("E2E-18 the bubble sits above the Details overlay, below the drawer, clear of the Undo toast", async ({ page }) => {
    await createChannel(page);
    const bubble = page.locator("#pa-bubble");
    const z = (sel: string) => page.locator(sel).evaluate((el) => Number(getComputedStyle(el).zIndex) || 0);
    const onTop = () =>
      bubble.evaluate((el) => {
        const r = el.getBoundingClientRect();
        const hit = document.elementFromPoint(r.x + r.width / 2, r.y + r.height / 2);
        return !!hit && el.contains(hit);
      });

    // Details fills the phone screen; the bubble stays on top of it
    await openDetails(page);
    await expect(bubble).toBeVisible();
    expect(await z("#pa-bubble")).toBeGreaterThan(await z("#details-panel"));
    expect(await onTop()).toBe(true);

    // the drawer's dim overlay is under the bubble; the drawer itself is over it
    await page.locator("#details-panel-back").click();
    await expect(page.locator("#details-panel")).toBeHidden();
    await page.locator('label[for="app-drawer"][aria-label="Open the menu"]').first().click();
    await expect(page.locator("#app-drawer-overlay")).toBeVisible();
    expect(await z("#pa-bubble")).toBeGreaterThan(await z("#app-drawer-overlay"));
    expect(await z("#app-nav")).toBeGreaterThan(await z("#pa-bubble"));
    await page.locator("#app-drawer-overlay").click({ position: { x: 380, y: 400 } });
    await expect(page.locator("#app-drawer-overlay")).toBeHidden();

    // the Undo toast after an archive sits clear of the bubble
    await openDetails(page);
    await page.locator("#archive-channel").click();
    const alert = page.locator("#sidebar-undo-toast-alert");
    await expect(alert).toBeVisible();
    const a = (await alert.boundingBox())!;
    const b = (await bubble.boundingBox())!;
    const overlap = !(b.x > a.x + a.width || b.x + b.width < a.x || b.y > a.y + a.height || b.y + b.height < a.y);
    expect(overlap).toBe(false);
  });
});
