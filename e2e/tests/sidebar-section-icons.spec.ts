// Section icons and the tinted header (design B): the editor's icon slot and
// its emoji picker (assets/js/sidebar/emoji_picker.js), Set icon… saving at
// once, Remove icon, the keyboard, dismissal (Esc, a press on the slot, on
// blank space), a patch while open, a rename made elsewhere meanwhile, and the
// header's measurements. Then the full set: a search across it, the group
// tabs, arrows across groups; and the picker alone on a blank page. Section names are this spec's own, so it doesn't lean
// on sidebar-sections.spec.ts's fresh-DB assumptions.
import { readFileSync } from "node:fs";
import { test, expect, Page } from "@playwright/test";
import { createChannel, gotoLive, reload, send, uniq } from "./helpers";

const project = (page: Page) => page.locator("#sidebar-projects > [data-repo-id]").first();
const section = (page: Page, name: string) => page.locator(`ul[data-section-name="${name}"]`);
const header = (page: Page, name: string) => section(page, name).locator("[data-section-header]");
const headerIcon = (page: Page, name: string) => header(page, name).locator('[id^="sidebar-section-icon-"]');
const toggle = (page: Page, name: string) => header(page, name).locator("[data-section-handle]");
const picker = (page: Page) => page.locator("#sidebar-emoji-picker");
const search = (page: Page) => picker(page).getByLabel("Search emoji");
// An emoji can be in Suggested and in its own group: the first one shown
const cell = (page: Page, emoji: string) => picker(page).locator(`[data-emoji="${emoji}"]:visible`).first();
const groupCells = (page: Page, key: string) => picker(page).locator(`section[data-group="${key}"] [data-emoji]`);
const tab = (page: Page, name: string) => picker(page).getByRole("toolbar", { name: "Emoji groups" }).getByRole("button", { name, exact: true });
const menu = (page: Page) => page.locator("#sidebar-menu");
const renameEditor = (page: Page, name: string) => section(page, name).locator('[data-section-editor="rename"]');

async function newSection(page: Page, name: string, icon?: string): Promise<string> {
  await project(page).locator(".group\\/proj").hover();
  await project(page).locator("[data-new-section]").click();
  const editor = project(page).locator('[data-section-editor="create"]');
  const input = editor.locator("input[name=name]");
  await expect(input).toBeFocused();
  if (icon) {
    await editor.locator("[data-icon-slot]").click();
    await expect(picker(page)).toBeVisible();
    await search(page).fill(icon);
    await search(page).press("Enter");
    await expect(picker(page)).toBeHidden();
    await expect(input).toBeFocused();
  }
  await input.fill(name);
  await input.press("Enter");
  await expect(section(page, name)).toBeAttached();
  await expect(input).toBeHidden();
  return (await section(page, name).getAttribute("data-section-id"))!;
}

async function sectionMenu(page: Page, name: string, item: string) {
  await header(page, name).hover();
  await header(page, name).locator("[data-menu]").click();
  await expect(menu(page)).toBeVisible();
  await menu(page).getByRole("menuitem", { name: item, exact: true }).click();
}

/** A spot in the sidebar that can't take focus: the "Direct messages" label. */
async function clickBlank(page: Page) {
  await page.getByText("Direct messages", { exact: true }).first().click();
}

async function patchFrom(page: Page, channelId: string) {
  const other = await page.context().newPage();
  await gotoLive(other, `/channels/${channelId}`);
  const text = uniq("ping");
  await send(other, text);
  await expect(other.locator("#timeline")).toContainText(text);
  await other.close();
}

test.describe("section icons", () => {
  test.beforeEach(async ({ page }) => {
    await page.addInitScript(() => {
      // toasts would sit over the sidebar
      document.addEventListener("DOMContentLoaded", () => {
        const s = document.createElement("style");
        s.textContent = "#flash-group{display:none}";
        document.head.append(s);
      });
    });
  });

  test("I1: + New section → pick 🚀 → name → Enter; the slot toggles the picker; the icon survives a reload", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    await project(page).locator(".group\\/proj").hover();
    await project(page).locator("[data-new-section]").click();
    const editor = project(page).locator('[data-section-editor="create"]');
    const slot = editor.locator("[data-icon-slot]");
    await expect(slot).toHaveAttribute("aria-label", "Add section icon");

    await slot.click();
    await expect(picker(page)).toBeVisible();
    await expect(search(page)).toBeFocused();
    await expect(slot).toHaveAttribute("aria-expanded", "true");

    // a press on the slot while open closes it, and the click doesn't reopen it
    await slot.click();
    await expect(picker(page)).toBeHidden();
    await page.waitForTimeout(300);
    await expect(picker(page)).toBeHidden();
    await expect(editor).toBeVisible();
    await expect(slot).toHaveAttribute("aria-expanded", "false");
    await slot.click();
    await expect(picker(page)).toBeVisible();

    await cell(page, "🚀").click();
    await expect(picker(page)).toBeHidden();
    await expect(slot).toHaveAttribute("data-filled", "");
    await expect(slot).toHaveAttribute("aria-label", "Section icon: 🚀, change");
    const input = editor.locator("input[name=name]");
    await expect(input).toBeFocused();
    const name = uniq("Releases");
    await input.fill(name);
    await input.press("Enter");

    await expect(headerIcon(page, name)).toHaveText("🚀");
    await expect(headerIcon(page, name)).toHaveAttribute("aria-hidden", "true");
    await expect(toggle(page, name)).toHaveAccessibleName(name);
    await reload(page);
    await expect(headerIcon(page, name)).toHaveText("🚀");
  });

  test("I2: Set icon… opens with the search focused; a pick saves at once; Esc keeps the old icon; blank space closes both", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Bugs");
    await newSection(page, name);
    await expect(headerIcon(page, name)).toHaveCount(0);

    await sectionMenu(page, name, "Set icon…");
    await expect(picker(page)).toBeVisible();
    await expect(search(page)).toBeFocused();
    await search(page).fill("bug");
    await expect(picker(page).locator("[data-emoji]:visible").first()).toHaveAttribute("data-emoji", "🐛");
    await search(page).press("ArrowDown");
    await expect(cell(page, "🐛")).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(headerIcon(page, name)).toHaveText("🐛");
    await expect(picker(page)).toBeHidden();
    await expect(renameEditor(page, name)).toBeHidden();
    await expect(toggle(page, name)).toBeFocused();

    // Esc: the picker closes, the editor stays with the name focused, the icon is kept
    await sectionMenu(page, name, "Change icon…");
    await expect(picker(page)).toBeVisible();
    await expect(cell(page, "🐛")).toHaveAttribute("aria-pressed", "true");
    await page.keyboard.press("Escape");
    await expect(picker(page)).toBeHidden();
    const input = renameEditor(page, name).locator("input[name=name]");
    await expect(input).toBeFocused();
    await expect(headerIcon(page, name)).toHaveText("🐛");
    await page.keyboard.press("Escape");
    await expect(renameEditor(page, name)).toBeHidden();

    // a press on blank sidebar space closes the picker and the editor
    await sectionMenu(page, name, "Change icon…");
    await expect(picker(page)).toBeVisible();
    await clickBlank(page);
    await expect(picker(page)).toBeHidden();
    await expect(renameEditor(page, name)).toBeHidden();
    await expect(section(page, name).locator('[id^="sidebar-section-label-"]')).toBeVisible();
    await expect(headerIcon(page, name)).toHaveText("🐛");

    // a press on the name input closes only the picker
    await sectionMenu(page, name, "Change icon…");
    await expect(picker(page)).toBeVisible();
    await input.click();
    await expect(picker(page)).toBeHidden();
    await expect(renameEditor(page, name)).toBeVisible();
    await expect(input).toBeFocused();
  });

  test("I2b: a pick during a rename saves the icon with the old name; Enter during the save still saves the name", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Design");
    await newSection(page, name);

    await sectionMenu(page, name, "Rename section");
    const editor = renameEditor(page, name);
    const input = editor.locator("input[name=name]");
    await expect(input).toBeFocused();
    await input.fill("New na");
    await editor.locator("[data-icon-slot]").click();
    await cell(page, "🎨").click();
    await expect(headerIcon(page, name)).toHaveText("🎨");
    await expect(picker(page)).toBeHidden();
    await expect(editor).toBeVisible();
    await expect(input).toHaveValue("New na");
    await expect(input).toBeFocused();
    await page.keyboard.press("Escape");
    await expect(editor).toBeHidden();
    await expect(section(page, name)).toBeAttached();
    await expect(headerIcon(page, name)).toHaveText("🎨");

    // the icon's reply held back: Enter right after the pick saves the name too
    await page.evaluate(() => (window as any).liveSocket.enableLatencySim(500));
    try {
      await sectionMenu(page, name, "Rename section");
      const renamed = uniq("Art");
      await input.fill(renamed);
      await editor.locator("[data-icon-slot]").click();
      await cell(page, "🧪").click();
      await input.press("Enter");
      await expect(section(page, renamed)).toBeAttached();
      await expect(headerIcon(page, renamed)).toHaveText("🧪");
    } finally {
      await page.evaluate(() => (window as any).liveSocket.disableLatencySim());
    }
  });

  test("I2c: a pick on a new section only fills the slot; clicking away creates nothing", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const before = await page.locator("ul[data-section-id]").count();
    await project(page).locator(".group\\/proj").hover();
    await project(page).locator("[data-new-section]").click();
    const editor = project(page).locator('[data-section-editor="create"]');
    await editor.locator("[data-icon-slot]").click();
    await cell(page, "🚀").click();
    await expect(editor.locator("[data-icon-slot]")).toHaveAttribute("data-filled", "");
    await clickBlank(page);
    await expect(editor).toBeHidden();
    await page.waitForTimeout(300);
    expect(await page.locator("ul[data-section-id]").count()).toBe(before);

    // the next open starts empty
    await project(page).locator(".group\\/proj").hover();
    await project(page).locator("[data-new-section]").click();
    await expect(editor.locator("[data-icon-slot]")).not.toHaveAttribute("data-filled", "");
  });

  test("I3: any typed emoji is offered as Use this emoji; text with no match says so; two emoji aren't offered", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Magic");
    await newSection(page, name);
    await sectionMenu(page, name, "Set icon…");
    const use = picker(page).locator(".emoji-use");

    await search(page).fill("🦄🦄");
    await expect(use).toBeHidden();
    await expect(picker(page)).toContainText("No match. Type or paste the emoji itself.");
    await expect(picker(page).locator("[data-emoji]:visible")).toHaveCount(0);
    await search(page).fill("zzzqx");
    await expect(picker(page)).toContainText("No match. Type or paste the emoji itself.");
    await expect(use).toBeHidden();
    await search(page).fill("🦄");
    await expect(use).toBeVisible();
    await expect(use).toContainText("Use this emoji");
    await search(page).press("Enter");
    await expect(headerIcon(page, name)).toHaveText("🦄");
  });

  test("I4: Remove icon saves at once; the name then starts where a section without one does", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const plain = uniq("Plain");
    await newSection(page, plain);
    const name = uniq("Ship");
    await newSection(page, name, "🚢");
    await expect(headerIcon(page, name)).toHaveText("🚢");

    await sectionMenu(page, name, "Change icon…");
    await picker(page).getByRole("button", { name: "Remove icon" }).click();
    await expect(headerIcon(page, name)).toHaveCount(0);
    const a = (await section(page, name).locator('[id^="sidebar-section-label-"]').boundingBox())!;
    const b = (await section(page, plain).locator('[id^="sidebar-section-label-"]').boundingBox())!;
    expect(Math.abs(a.x - b.x)).toBeLessThan(1);

    await sectionMenu(page, name, "Set icon…");
    await expect(picker(page).getByRole("button", { name: "Remove icon" })).toBeHidden();
  });

  test("I5: keyboard only: Shift+F10 → Set icon… → arrows → Enter; the menus then name the icon", async ({ page }) => {
    const ch = await createChannel(page, uniq("icons"));
    const name = uniq("Keys");
    await newSection(page, name);

    await toggle(page, name).focus();
    await page.keyboard.press("Shift+F10");
    await expect(menu(page)).toBeVisible();
    await page.keyboard.press("ArrowDown");
    await expect(menu(page).getByRole("menuitem", { name: "Set icon…" })).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(search(page)).toBeFocused();
    await page.keyboard.press("ArrowDown"); // 🚀
    await page.keyboard.press("ArrowRight"); // 🐛
    await page.keyboard.press("ArrowDown"); // the next row's second: 📝
    await expect(cell(page, "📝")).toBeFocused();
    await page.keyboard.press("ArrowUp");
    await page.keyboard.press("ArrowUp");
    await expect(search(page)).toBeFocused();
    await page.keyboard.press("ArrowDown");
    await page.keyboard.press("End"); // the last flag
    await expect(groupCells(page, "flags").last()).toBeFocused();
    await page.keyboard.press("Home");
    await page.keyboard.press("Enter");
    await expect(headerIcon(page, name)).toHaveText("🚀");
    await expect(toggle(page, name)).toBeFocused();
    await expect(toggle(page, name)).toHaveAccessibleName(name);

    // Tab stays inside: search → tabs → grid → Remove → search
    await page.keyboard.press("Shift+F10");
    await menu(page).getByRole("menuitem", { name: "Change icon…" }).focus();
    await page.keyboard.press("Enter");
    await expect(search(page)).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(tab(page, "Suggested")).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(picker(page).locator("[data-emoji]").first()).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(picker(page).getByRole("button", { name: "Remove icon" })).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(search(page)).toBeFocused();
    await page.keyboard.press("Escape");
    await page.keyboard.press("Escape");

    // the row menu's Move to section names it with the icon
    await page.locator(`#sidebar-channel-${ch}`).focus();
    await page.keyboard.press("Shift+F10");
    await menu(page).getByRole("menuitem", { name: "Move to section" }).click();
    await expect(page.locator("#sidebar-submenu").getByRole("menuitemradio", { name: `🚀 ${name}` })).toBeVisible();
  });

  test("I6: the editor and the open picker survive an unread patch; then blank space closes both", async ({ page }) => {
    const other = await createChannel(page, uniq("patch"));
    await createChannel(page, uniq("patch-here"));
    const name = uniq("Patched");
    await newSection(page, name);
    await sectionMenu(page, name, "Set icon…");
    await search(page).fill("ro");
    await patchFrom(page, other);
    await expect(page.locator(`#sidebar-row-${other}`)).toHaveAttribute("data-unread", "true", { timeout: 30_000 });
    await expect(picker(page)).toBeVisible();
    await expect(search(page)).toHaveValue("ro");
    await expect(renameEditor(page, name)).toBeVisible();
    await expect(renameEditor(page, name).locator("[data-icon-slot]")).toHaveAttribute("aria-expanded", "true");

    await clickBlank(page);
    await expect(picker(page)).toBeHidden();
    await expect(renameEditor(page, name)).toBeHidden();
  });

  test("I7: the header is 28px with or without an icon; rows sit on a 1px rail 17px in", async ({ page }) => {
    const ch = await createChannel(page, uniq("rail"));
    const plain = uniq("Flat");
    await newSection(page, plain);
    const name = uniq("Tall");
    await newSection(page, name, "👩‍💻");

    for (const n of [plain, name]) {
      const box = (await header(page, n).boundingBox())!;
      expect(box.height).toBe(28);
    }

    await page.locator(`#sidebar-row-${ch}`).hover();
    await page.locator(`#sidebar-row-menu-${ch}`).click();
    await menu(page).getByRole("menuitem", { name: "Move to section" }).click();
    await page.locator("#sidebar-submenu").getByRole("menuitemradio", { name: `👩‍💻 ${name}` }).click();
    const row = section(page, name).locator(`#sidebar-row-${ch}`);
    await expect(row).toBeAttached();
    const head = (await header(page, name).boundingBox())!;
    const rail = await row.evaluate(el => {
      const s = getComputedStyle(el, "::before");
      return { width: s.width, left: el.getBoundingClientRect().left };
    });
    expect(rail.width).toBe("1px");
    expect(Math.round(rail.left - head.x)).toBe(17);
  });

  test("I9: a rename made elsewhere while the picker is open isn't undone by the pick", async ({ page, context }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Ops");
    const id = await newSection(page, name);
    await sectionMenu(page, name, "Set icon…");
    await expect(picker(page)).toBeVisible();

    const other = await context.newPage();
    await gotoLive(other, "/agents");
    const renamed = uniq("Infra");
    await other.locator(`#sidebar-section-${id} [data-section-header]`).hover();
    await other.locator(`#sidebar-section-menu-${id}`).click();
    await other.locator("#sidebar-menu").getByRole("menuitem", { name: "Rename section" }).click();
    const input = other.locator(`#sidebar-rename-section-${id} input[name=name]`);
    await expect(input).toBeFocused();
    await input.fill(renamed);
    await input.press("Enter");
    await expect(other.locator(`#sidebar-section-${id}`)).toHaveAttribute("data-section-name", renamed);
    await other.close();

    await page.bringToFront();
    await cell(page, "🎯").click();
    await expect(page.locator(`#sidebar-section-${id}`)).toHaveAttribute("data-section-name", renamed);
    await expect(page.locator(`#sidebar-section-icon-${id}`)).toHaveText("🎯");
  });

  test("I12: the search covers the whole set: taco, flag japan; Suggested steps aside meanwhile", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Lunch");
    await newSection(page, name);
    await sectionMenu(page, name, "Set icon…");
    await expect(picker(page).locator("[data-emoji]")).not.toHaveCount(0);
    expect(await picker(page).locator("[data-emoji]").count()).toBeGreaterThan(1800);

    await search(page).fill("taco");
    await expect(picker(page).locator("[data-emoji]:visible")).toHaveCount(1);
    await expect(cell(page, "🌮")).toBeVisible();
    await expect(picker(page).locator('section[data-group="suggested"]')).toBeHidden();
    await expect(picker(page).getByRole("heading", { name: "Food & Drink" })).toBeVisible();
    await expect(tab(page, "Smileys & Emotion")).toBeDisabled();

    await search(page).fill("flag japan");
    await expect(cell(page, "🇯🇵")).toBeVisible();
    await expect(cell(page, "🇫🇷")).toHaveCount(0);
    await search(page).fill("");
    await expect(picker(page).locator('section[data-group="suggested"]')).toBeVisible();
    await search(page).fill("flag japan");
    await cell(page, "🇯🇵").click();
    await expect(headerIcon(page, name)).toHaveText("🇯🇵");
  });

  test("I13: a group tab jumps there and the tabs follow the scroll; arrows cross from one group into the next", async ({ page }) => {
    await createChannel(page, uniq("icons"));
    const name = uniq("Tabs");
    await newSection(page, name);
    await sectionMenu(page, name, "Set icon…");
    const scroller = picker(page).locator(".emoji-scroll");
    await expect(tab(page, "Suggested")).toHaveAttribute("aria-current", "true");

    await tab(page, "Food & Drink").click();
    await expect(tab(page, "Food & Drink")).toHaveAttribute("aria-current", "true");
    await expect(tab(page, "Suggested")).not.toHaveAttribute("aria-current", "true");
    const food = picker(page).locator('section[data-group="food-drink"]');
    const [top, at] = await Promise.all([scroller.evaluate((el) => el.scrollTop), food.evaluate((el) => (el as HTMLElement).offsetTop)]);
    expect(Math.abs(top - at)).toBeLessThanOrEqual(1);
    await expect(picker(page).getByRole("heading", { name: "Food & Drink" })).toBeInViewport();

    // scrolling by hand moves the mark
    await scroller.evaluate((el) => (el.scrollTop = 0));
    await expect(tab(page, "Suggested")).toHaveAttribute("aria-current", "true");

    // ←/→ along the tabs, Enter jumps, and Tab from there lands in that group
    await tab(page, "Suggested").focus();
    await page.keyboard.press("ArrowRight");
    await expect(tab(page, "Smileys & Emotion")).toBeFocused();
    await page.keyboard.press("Enter");
    await expect(tab(page, "Smileys & Emotion")).toHaveAttribute("aria-current", "true");
    await page.keyboard.press("Tab");
    await expect(groupCells(page, "smileys-emotion").first()).toBeFocused();

    // the tabs' Tab stop is the current group's, not the last one roved to
    await page.keyboard.press("Shift+Tab");
    await expect(tab(page, "Smileys & Emotion")).toBeFocused();
    await page.keyboard.press("ArrowRight");
    await page.keyboard.press("ArrowRight");
    await expect(tab(page, "Animals & Nature")).toBeFocused();
    await page.keyboard.press("Shift+Tab");
    await expect(search(page)).toBeFocused();
    await page.keyboard.press("Tab");
    await expect(tab(page, "Smileys & Emotion")).toBeFocused();

    // ↓ on a tab goes into its group, at the first cell
    await page.keyboard.press("ArrowRight");
    await page.keyboard.press("ArrowRight");
    await page.keyboard.press("ArrowRight");
    await expect(tab(page, "Food & Drink")).toBeFocused();
    await page.keyboard.press("ArrowDown");
    await expect(groupCells(page, "food-drink").first()).toBeFocused();
    await expect(tab(page, "Food & Drink")).toHaveAttribute("aria-current", "true");

    // Suggested's 32 are four rows of 8: ↓ from its last row lands in the
    // same column of Smileys' first row, ↑ goes back, → from its last cell too
    await scroller.evaluate((el) => (el.scrollTop = 0));
    const suggested = groupCells(page, "suggested");
    await suggested.nth(26).focus();
    await page.keyboard.press("ArrowDown");
    await expect(groupCells(page, "smileys-emotion").nth(2)).toBeFocused();
    await page.keyboard.press("ArrowUp");
    await expect(suggested.nth(26)).toBeFocused();
    await suggested.last().focus();
    await page.keyboard.press("ArrowRight");
    await expect(groupCells(page, "smileys-emotion").first()).toBeFocused();
    await page.keyboard.press("ArrowLeft");
    await expect(suggested.last()).toBeFocused();
    // and from Smileys' first row ↑ goes to Suggested's last row, same column
    await groupCells(page, "smileys-emotion").nth(5).focus();
    await page.keyboard.press("ArrowUp");
    await expect(suggested.nth(29)).toBeFocused();
  });
});

test.describe("section icons on a touch screen", () => {
  test.use({ hasTouch: true, isMobile: true, viewport: { width: 390, height: 844 } });

  test("I8: the picker opens from the slot, stays inside the viewport, and a tap picks", async ({ page }) => {
    await createChannel(page, uniq("touch"));
    await gotoLive(page, "/channels/new");
    await page.locator('label[for="app-drawer"][aria-label="Open the menu"]').first().click();
    await project(page).locator("[data-new-section]").tap();
    const editor = project(page).locator('[data-section-editor="create"]');
    await editor.locator("[data-icon-slot]").tap();
    await expect(picker(page)).toBeVisible();
    const box = (await picker(page).boundingBox())!;
    expect(box.x).toBeGreaterThanOrEqual(4);
    expect(box.x + box.width).toBeLessThanOrEqual(390 - 4);
    await cell(page, "🌴").tap();
    await expect(picker(page)).toBeHidden();
    await expect(editor.locator("[data-icon-slot]")).toHaveAttribute("aria-label", "Section icon: 🌴, change");
    const name = uniq("Palm");
    await editor.locator("input[name=name]").fill(name);
    await editor.locator("input[name=name]").press("Enter");
    await expect(headerIcon(page, name)).toHaveText("🌴");
  });
});

// The picker on its own, on a blank page: a refused save, and a reopen while a
// save is still in flight. The server accepts every emoji the picker offers,
// so neither comes up in the app.
test.describe("the emoji picker on its own", () => {
  const source = readFileSync(new URL("../../assets/js/sidebar/emoji_picker.js", import.meta.url), "utf8")
    .replace(/^import DATA from .*$/m, `const DATA = ${readFileSync(new URL("../../assets/js/sidebar/emoji_data.js", import.meta.url), "utf8").split("export default ")[1]}`)
    .replace(/^export default class/m, "class")
    .replace(/^export /gm, "");

  async function mount(page: Page) {
    // no app CSS here: the panel's fixed height keeps 1,900 cells inside the viewport
    await page.setContent(`<style>.emoji-scroll{height:16rem;overflow-y:auto}</style><button id="anchor">Icon</button><div id="picker" popover="auto"></div>`);
    await page.addScriptTag({
      content: `${source}
        window.picks = [];
        window.replies = [];
        window.picker = new EmojiPicker(document.getElementById("picker"), {
          onPick: icon => { window.picks.push(icon); return new Promise(resolve => window.replies.push(resolve)); },
          onDismiss: () => {},
        });
        window.openPicker = () => window.picker.open({anchor: document.getElementById("anchor"), current: ""});`,
    });
    await page.evaluate(() => (window as any).openPicker());
  }
  const p = (page: Page) => page.locator("#picker");

  test("I10: a refused save keeps the picker open, with the error said and the search focused", async ({ page }) => {
    await mount(page);
    await p(page).locator('[data-emoji="🐛"]').first().click();
    await expect(p(page)).toHaveAttribute("aria-busy", "true");
    await page.evaluate(() => (window as any).replies[0]({ ok: false, error: "Icon must be a single emoji" }));
    await expect(p(page)).not.toHaveAttribute("aria-busy");
    await expect(p(page).getByRole("alert")).toHaveText("Icon must be a single emoji");
    await expect(p(page)).toBeVisible();
    await expect(p(page).getByLabel("Search emoji")).toBeFocused();

    // and it takes the next pick: this one saves and closes it
    await p(page).locator('[data-emoji="🚀"]').first().click();
    await page.evaluate(() => (window as any).replies[1]({ ok: true }));
    await expect(p(page)).toBeHidden();
    expect(await page.evaluate(() => (window as any).picks)).toEqual(["🐛", "🚀"]);
  });

  test("I11: reopened while a save is in flight, it takes a pick at once; the late reply doesn't close it", async ({ page }) => {
    await mount(page);
    await p(page).locator('[data-emoji="🐛"]').first().click();
    await page.evaluate(() => (window as any).picker.hide());
    await expect(p(page)).toBeHidden();
    await page.evaluate(() => (window as any).openPicker());
    await expect(p(page)).not.toHaveAttribute("aria-busy");
    await p(page).locator('[data-emoji="🚀"]').first().click();
    expect(await page.evaluate(() => (window as any).picks)).toEqual(["🐛", "🚀"]);
    await page.evaluate(() => (window as any).replies[0]({ ok: true }));
    await expect(p(page)).toBeVisible();
    await expect(p(page)).toHaveAttribute("aria-busy", "true"); // still the second save's
    await page.evaluate(() => (window as any).replies[1]({ ok: true }));
    await expect(p(page)).toBeHidden();
  });
});
