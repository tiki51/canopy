import { test, expect, Page } from "@playwright/test";
import fs from "node:fs";
import path from "node:path";
import crypto from "node:crypto";
import { gotoLive, reload, createChannel, send, timeline, uniq } from "./helpers";

// The memory vault (Canopy.Vault): the /memory page, outside (Obsidian) edits,
// conflicts, chips, ⌘K, Search and Settings. Notes are written through the UI,
// by the fake agent (memory_note_write over MCP), or straight into the vault folder
// the way Obsidian would. The vault is the folder next to the e2e database,
// as bin/server.sh pins it (cwd is e2e/).
const VAULT = path.resolve(process.cwd(), "..", process.env.CANOPY_DB || "canopy_e2e.db").replace(/\.db$/, "_vault");

const file = (rel: string) => path.join(VAULT, rel);
const sha = (rel: string) => crypto.createHash("sha256").update(fs.readFileSync(file(rel))).digest("hex");

function writeNow(rel: string, body: string, front: Record<string, string> = {}) {
  const keys = Object.entries(front);
  const head = keys.length ? `---\n${keys.map(([k, v]) => `${k}: ${v}`).join("\n")}\n---\n` : "";
  fs.mkdirSync(path.dirname(file(rel)), { recursive: true });
  fs.writeFileSync(file(rel), head + body);
}

/** Writes a note file the way Obsidian would, then waits out the server's 2 s sweep throttle (`:vault_sweep_ms`). */
async function writeNote(rel: string, body: string, front: Record<string, string> = {}) {
  writeNow(rel, body, front);
  await new Promise((r) => setTimeout(r, 2_100));
}

/** An agent's page, by name. */
async function agentPage(page: Page, name: string) {
  await gotoLive(page, "/agents");
  const href = await page.locator('a[href^="/agents/agt_"]', { hasText: new RegExp(`^\\s*@${name}\\b`) }).first().getAttribute("href");
  await gotoLive(page, href!);
}

const noteUrl = (slug: string, vault = "team") => `/memory?vault=${encodeURIComponent(vault)}&note=${encodeURIComponent(slug)}`;

/** The page's focus rescan (`.VaultFocus`) runs at most every 5 s; wait it out, then refocus. */
async function refocus(page: Page) {
  await page.waitForTimeout(5_200);
  await page.evaluate(() => window.dispatchEvent(new Event("focus")));
}

/** Opens a note's ⋯ menu and clicks an item. */
async function menu(page: Page, item: string) {
  await page.locator("#note-menu-toggle").click();
  await page.locator(`#${item}`).click();
}

/** Flips Settings → Memory → "Memory vault (experimental)"; a no-op when CANOPY_MEMORY_VAULT=1 forces it on. */
async function setVault(page: Page, on: boolean) {
  await gotoLive(page, "/settings");
  if (await page.locator("#memory-vault-forced").count()) return;
  const box = page.locator("#memory-vault");
  if ((await box.isChecked()) !== on) await box.click();
  if (on) await expect(page.locator("#vault-settings")).toBeVisible({ timeout: 20_000 });
  else await expect(page.locator("#vault-settings")).toHaveCount(0);
  await expect(page.locator("#memory-vault-error")).toHaveCount(0);
}

// The vault is off by default; turn it on for this file only, and off again after,
// so the specs that run later see main's memory and notes.
test.beforeAll(async ({ browser }) => {
  const page = await browser.newPage();
  await setVault(page, true);
  await page.close();
  expect(fs.existsSync(VAULT), `vault dir ${VAULT}`).toBeTruthy();
});

test.afterAll(async ({ browser }) => {
  const page = await browser.newPage();
  await setVault(page, false);
  await page.close();
});

test.describe("memory vault", () => {

  test("E2E-1 an agent's memory_note_write shows on /memory and its panel; an outside edit follows", async ({ page }) => {
    const slug = uniq("smoke");
    await createChannel(page);
    await send(page, `@backend remember note \`${slug}\` in mine: Smoke body from the fake agent.`);
    await expect(timeline(page)).toContainText("memory_note_write:", { timeout: 20_000 });

    await gotoLive(page, `/memory?q=${slug}`);
    await expect(page.locator("#memory-results")).toContainText(slug);

    // the agent's own panel
    await agentPage(page, "backend");
    await expect(page.locator("#agent-memory-panel")).toContainText(slug);

    // edit the file on disk; the note view picks it up on refocus
    const rel = `agents/backend/${slug}.md`;
    expect(fs.existsSync(file(rel))).toBeTruthy();
    await gotoLive(page, noteUrl(slug, (await agentVault(page, "backend"))));
    await expect(page.locator("#note-body")).toContainText("Smoke body");
    fs.appendFileSync(file(rel), "\nEdited in Obsidian: a longer line.\n");
    await refocus(page);
    await expect(page.locator("#note-body")).toContainText("Edited in Obsidian");
  });

  test("E2E-2 create in the UI with [[ autocomplete, then the chip opens the target", async ({ page }) => {
    const target = uniq("target");
    await writeNote(`team/${target}.md`, "The target body.\n", { title: target });
    await gotoLive(page, "/memory?new=1");
    await page.locator("#note-form_title").fill(uniq("linker"));
    await page.locator("#note-form_where").selectOption("team");
    const body = page.locator("#note-body-input");
    await body.click();
    await page.keyboard.type(`See [[${target.slice(0, 8)}`);
    await expect(page.locator("#note-complete [role=option]").first()).toBeVisible();
    await expect(page.locator("#note-complete")).toContainText(target);
    await page.keyboard.press("Enter");
    await expect(body).toHaveValue(`See [[${target}]]`);
    await page.locator("#save-note").click();
    const chip = page.locator("#note-body a.note-chip", { hasText: target });
    await expect(chip).toBeVisible();
    await chip.click();
    await expect(page).toHaveURL(new RegExp(`note=${target}`));
    await expect(page.locator("#note-title")).toHaveText(target);
  });

  test("E2E-3 an outside edit of a different length shows after refocus", async ({ page }) => {
    const slug = uniq("outside");
    await writeNote(`team/${slug}.md`, "Before the edit.\n", { title: slug });
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-body")).toContainText("Before the edit.");
    await writeNote(`team/${slug}.md`, "After a much longer edit made in Obsidian.\n", { title: `${slug} renamed` });
    await refocus(page);
    await expect(page.locator("#note-body")).toContainText("After a much longer edit");
    await expect(page.locator("#note-title")).toHaveText(`${slug} renamed`);
    await expect(page.locator("#memory-list")).toContainText(`${slug} renamed`);
  });

  test("E2E-4 a same-size edit in the same second as a UI save is still seen (racy rule)", async ({ page }) => {
    const slug = uniq("racy");
    await writeNote(`team/${slug}.md`, "seed\n", { title: slug });
    await gotoLive(page, noteUrl(slug) + "&edit=1");
    await page.locator("#note-body-input").fill("- [ ] ship it");
    await page.locator("#save-note").click();
    await expect.poll(() => fs.readFileSync(file(`team/${slug}.md`), "utf8")).toContain("- [ ] ship it");
    const before = fs.statSync(file(`team/${slug}.md`));
    const bytes = fs.readFileSync(file(`team/${slug}.md`), "utf8");
    fs.writeFileSync(file(`team/${slug}.md`), bytes.replace("- [ ] ship it", "- [x] ship it"));
    // same size, and the mtime put back to the save's second: only the racy rule can see it
    fs.utimesSync(file(`team/${slug}.md`), before.atime, before.mtime);
    const after = fs.statSync(file(`team/${slug}.md`));
    expect(after.size).toBe(before.size);
    expect(Math.floor(after.mtimeMs / 1000)).toBe(Math.floor(before.mtimeMs / 1000));
    await refocus(page);
    await expect(page.locator("#note-body")).toContainText("ship it");
    await expect(page.locator("#note-body input[type=checkbox][checked], #note-body li", { hasText: "ship it" }).first()).toBeVisible();
    await expect.poll(async () => (await page.locator("#note-body").innerHTML()).includes("[ ]") ? "unchecked" : "checked").toBe("checked");
  });

  test("E2E-5 conflict: an outside write while editing, then Save mine anyway wins", async ({ page }) => {
    const slug = uniq("conflict");
    await writeNote(`team/${slug}.md`, "Original.\n", { title: slug });
    await gotoLive(page, noteUrl(slug) + "&edit=1");
    await page.locator("#note-body-input").fill("Mine, typed in Canopy.");
    await writeNote(`team/${slug}.md`, "Theirs, written in Obsidian.\n", { title: slug });
    await page.locator("#save-note").click();
    const alert = page.locator("#note-conflict");
    await expect(alert).toContainText("changed while you were editing");
    await expect(alert).toContainText("outside Canopy");
    await page.locator("#note-conflict-theirs summary").click();
    await expect(page.locator("#note-conflict-theirs pre")).toContainText("Theirs, written in Obsidian.");
    await expect(page.locator("#note-body-input")).toHaveValue("Mine, typed in Canopy.");
    await page.locator("#save-anyway").click();
    await expect(page.locator("#note-body")).toContainText("Mine, typed in Canopy.");
    expect(fs.readFileSync(file(`team/${slug}.md`), "utf8")).toContain("Mine, typed in Canopy.");
  });

  test("E2E-6 Pin with a stale rev shows the conflict flash", async ({ page }) => {
    const slug = uniq("stalepin");
    await writeNote(`team/${slug}.md`, "Short.\n", { title: slug });
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-body")).toContainText("Short.");
    await writeNote(`team/${slug}.md`, "Changed behind the page.\n", { title: slug });
    await menu(page, "note-pin");
    await expect(page.locator("#flash-error")).toContainText("This note changed");
    await expect(page.locator("#note-body")).toContainText("Changed behind the page.");
    expect(fs.readFileSync(file(`team/${slug}.md`), "utf8")).not.toContain("pinned: true");
  });

  test("E2E-7 Delete moves the file to .trash and drops it from the list and Search", async ({ page }) => {
    const slug = uniq("trashme");
    await writeNote(`team/${slug}.md`, "Doomed zebrafish note.\n", { title: slug });
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-title")).toHaveText(slug);
    page.once("dialog", (d) => d.accept());
    await menu(page, "note-delete");
    await expect(page.locator("#flash-info")).toContainText("Moved to the vault's trash.");
    expect(fs.existsSync(file(`team/${slug}.md`))).toBeFalsy();
    expect(fs.existsSync(file(`.trash/team/${slug}.md`))).toBeTruthy();
    await expect(page.locator("#memory-list")).not.toContainText(slug);
    await gotoLive(page, `/search?q=${slug}&kind=memory`);
    await expect(page.locator("#search-results")).not.toContainText(slug);
  });

  test("E2E-8 ⌘K finds a note by title and Enter opens it", async ({ page }) => {
    const slug = uniq("palette");
    await writeNote(`team/${slug}.md`, "Found from the palette.\n", { title: `Palette ${slug}` });
    await gotoLive(page, "/memory");
    await page.keyboard.press("ControlOrMeta+k");
    await expect(page.locator("#cmdk-dialog")).toBeVisible();
    await page.keyboard.type(`Palette ${slug}`);
    const option = page.locator("#cmdk-list [role=option]", { hasText: `Palette ${slug}` }).first();
    await expect(option).toBeVisible();
    await expect(page.locator("#cmdk-list")).toContainText("Notes");
    await option.hover();
    await expect(page.locator('#cmdk-list [role=option][aria-selected="true"]')).toContainText(`Palette ${slug}`);
    await page.keyboard.press("Enter");
    await expect(page).toHaveURL(new RegExp(`note=${slug}`));
    await expect(page.locator("#note-body")).toContainText("Found from the palette.");
  });

  test("E2E-9 chat chips, and a hostile title escaped on every surface", async ({ page }) => {
    const dialogs: string[] = [];
    page.on("dialog", (d) => { dialogs.push(d.message()); d.dismiss(); });
    const slug = uniq("hostile");
    const title = `"<img src=x onerror=alert(1)>"`;
    await writeNote(`team/${slug}.md`, "Hostile body <script>alert(2)</script> [js](javascript:alert(3)) ![r](https://example.com/x.png)\n", { title, description: `"<b>bold</b>"` });
    await writeNote(`agents/backend/${slug}.md`, "Mine, hostile too.\n", { title });

    await createChannel(page);
    await send(page, `@backend say exactly \`chips: [[team/${slug}]] and [[nope-${slug}]]\``);
    const msg = timeline(page).locator(".note-chip").first();
    await expect(msg).toBeVisible({ timeout: 20_000 });
    await expect(timeline(page).locator(".note-chip", { hasText: "<img src=x onerror=alert(1)>" }).first()).toBeVisible();
    const html = await timeline(page).innerHTML();
    expect(html).toContain("&lt;img");
    await expect(page.locator('img[src="x"]')).toHaveCount(0);
    // the missing note is a dashed chip
    await expect(timeline(page).locator(`[title*="nope-${slug}"]`).first()).toBeVisible();
    await msg.click();
    await expect(page).toHaveURL(/\/memory\?/);

    for (const url of [`/memory?q=${slug}`, noteUrl(slug), `/search?q=${slug}&kind=memory`, `/search?q=${slug}`]) {
      await gotoLive(page, url);
      await page.waitForTimeout(300);
      await expect(page.locator('img[src="x"]')).toHaveCount(0);
      await expect(page.locator("b", { hasText: "bold" })).toHaveCount(0);
      await expect(page.locator('a[href^="javascript:"]')).toHaveCount(0);
      await expect(page.locator('#note-body img[src^="https://example.com"]')).toHaveCount(0);
    }
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-title")).toHaveText("<img src=x onerror=alert(1)>");
    expect(await page.title()).not.toContain("<img src=x onerror=alert(1)>x");

    // ⌘K renders rows in JS
    await page.keyboard.press("ControlOrMeta+k");
    await page.keyboard.type("img src");
    await expect(page.locator("#cmdk-list [role=option]", { hasText: "onerror" }).first()).toBeVisible();
    await expect(page.locator('img[src="x"]')).toHaveCount(0);
    await page.keyboard.press("Escape");

    // the agent panel
    await agentPage(page, "backend");
    await expect(page.locator("#agent-memory-panel")).toContainText("onerror");
    await expect(page.locator('img[src="x"]')).toHaveCount(0);
    expect(dialogs).toEqual([]);
  });

  test("E2E-10 Search: the Memory tab finds a note, and All includes it", async ({ page }) => {
    const slug = uniq("searchable");
    await writeNote(`team/${slug}.md`, "The quokka migration plan lives here.\n", { title: `Quokka ${slug}` });
    await gotoLive(page, `/search?q=quokka&kind=memory`);
    const hit = page.locator("#search-results", { hasText: `Quokka ${slug}` });
    await expect(hit).toBeVisible();
    await expect(page.locator("#search-count-memory")).not.toHaveText("0");
    await gotoLive(page, `/search?q=quokka`);
    await expect(page.locator("#search-results")).toContainText(`Quokka ${slug}`);
    await page.locator("#search-results a", { hasText: `Quokka ${slug}` }).first().click();
    await expect(page).toHaveURL(new RegExp(`note=${slug}`));
  });

  test("E2E-11 Settings → Memory: path, counts, Obsidian links off, recall persists", async ({ page }) => {
    const slug = uniq("settings");
    await writeNote(`team/${slug}.md`, "x\n", { title: slug });
    await gotoLive(page, "/settings");
    const panel = page.locator("#memory-panel");
    await expect(panel).toBeVisible();
    await expect(page.locator("#vault-dir")).toContainText(path.basename(VAULT));
    await expect(page.locator("#vault-stored")).toContainText(/note/);

    const obsidian = page.locator("#memory-obsidian-links");
    const recall = page.locator("#memory-recall");
    await obsidian.uncheck();
    await recall.uncheck();
    await page.waitForTimeout(500);
    await reload(page);
    await expect(obsidian).not.toBeChecked();
    await expect(recall).not.toBeChecked();
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-title")).toHaveText(slug);
    await expect(page.locator('a[href^="obsidian://"]')).toHaveCount(0);

    await gotoLive(page, "/settings");
    await obsidian.check();
    await recall.check();
    await page.waitForTimeout(500);
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-obsidian")).toHaveAttribute("href", /^obsidian:\/\/open\?path=/);
  });

  test("E2E-12 a duplicate name (slug: nil) has a badge and opens by path", async ({ page }) => {
    const base = uniq("dup");
    await writeNote(`team/${base}.md`, "The exact one.\n", { title: `${base} exact` });
    await writeNote(`team/${base.replace("-", " ")}.md`, "The spaced one.\n", { title: `${base} spaced` });
    await gotoLive(page, `/memory?q=${base}`);
    await expect(page.locator("#memory-results")).toContainText(`${base} spaced`);
    await page.locator("#memory-results a", { hasText: `${base} spaced` }).click();
    await expect(page).toHaveURL(/path=team%2F/);
    await expect(page.locator("#note-body")).toContainText("The spaced one.");
    await expect(page.locator("#note-read-only")).toBeVisible();
    await expect(page.locator("#note-frontmatter-error")).toContainText(`same name as [[${base}]]`);
    await expect(page.locator("#edit-note")).toHaveCount(0);
  });

  test("E2E-13 unreadable frontmatter: badge, Save refused with the copy, bytes untouched", async ({ page }) => {
    const slug = uniq("brokenfm");
    const rel = `team/${slug}.md`;
    fs.writeFileSync(file(rel), `---\ntitle: [unclosed\ntags: [a\n---\nBody under broken frontmatter.\n`);
    const before = sha(rel);
    await gotoLive(page, noteUrl(slug));
    await expect(page.locator("#note-frontmatter-error")).toBeVisible();
    await page.locator("#edit-note").click();
    await page.locator("#note-body-input").fill("My replacement text.");
    await page.locator("#save-note").click();
    await expect(page.locator("#note-form-error")).toContainText("frontmatter can't be read");
    await expect(page.locator("#note-body-input")).toHaveValue("My replacement text.");
    expect(sha(rel)).toBe(before);
  });

  test("E2E-14 the 16 KB meter counts bytes (€), and Save shows the server's copy", async ({ page }) => {
    await gotoLive(page, "/memory?new=1");
    await page.locator("#note-form_title").fill(uniq("euro"));
    const body = page.locator("#note-body-input");
    await body.fill("€".repeat(4_950)); // 14,850 bytes: ~90 %
    await expect(page.locator("#note-meter")).toHaveClass(/text-warning/);
    await body.fill("€".repeat(5_464)); // 16,392 bytes, 5,464 chars
    await expect(page.locator("#note-meter")).toHaveClass(/text-error/);
    await expect(page.locator("#note-meter")).toContainText("16.0 / 16 KB");
    await page.locator("#save-note").click();
    await expect(page.locator("#note-body-error")).toContainText("a note holds 16 KB");
    await expect(body).toHaveValue("€".repeat(5_464));
  });
});

test("E2E-19 a note created on disk opens by URL straight away (no wait for the sweep throttle)", async ({ page }) => {
  const slug = uniq("fresh");
  await gotoLive(page, "/memory"); // a read: stamps the 2 s throttle for every scope
  writeNow(`team/${slug}.md`, "Created in Obsidian a moment ago.\n", { title: slug });
  await gotoLive(page, noteUrl(slug));
  await expect(page.locator("#note-body")).toContainText("Created in Obsidian");
});

test.describe("memory vault at phone width", () => {
  test.use({ viewport: { width: 390, height: 844 }, isMobile: true, hasTouch: true });

  test("E2E-15 list → note → back; editor usable; no horizontal scroll", async ({ page }) => {
    const slug = uniq("phone");
    await writeNote(`team/${slug}.md`, "A note read on a phone.\n", { title: `Phone ${slug}` });
    await gotoLive(page, `/memory?q=${slug}`);
    await expect(page.locator("#memory-list")).toBeVisible();
    const overflow = () => page.evaluate(() => document.documentElement.scrollWidth - document.documentElement.clientWidth);
    expect(await overflow()).toBeLessThanOrEqual(0);
    await page.locator("#memory-results a", { hasText: `Phone ${slug}` }).tap();
    await expect(page.locator("#note-body")).toContainText("A note read on a phone.");
    await expect(page.locator("#memory-list")).toBeHidden();
    expect(await overflow()).toBeLessThanOrEqual(0);
    await page.locator("#memory-back").tap();
    await expect(page.locator("#memory-list")).toBeVisible();
    await gotoLive(page, "/memory?new=1");
    await expect(page.locator("#note-body-input")).toBeVisible();
    await page.locator("#note-body-input").fill("typed on a phone");
    expect(await overflow()).toBeLessThanOrEqual(0);
  });
});

/** The `vault` URL value of an agent's scope, read from its own notes' links. */
async function agentVault(page: Page, name: string): Promise<string> {
  const href = await page.locator(`#agent-memory-panel a[href*="vault=agent"]`).first().getAttribute("href");
  const vault = new URL(href!, "http://x").searchParams.get("vault");
  expect(vault, `agent vault for ${name}`).toMatch(/^agent:/);
  return vault!;
}
