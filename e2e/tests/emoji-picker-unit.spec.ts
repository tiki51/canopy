import { test, expect } from "@playwright/test";
import { readFileSync } from "node:fs";
// The picker's pure parts run here in Node, like composer-tokens.spec.ts: the
// repo has no JS unit runner. The vectors are the ones the server's
// Canopy.Channels.Section tests use (test/canopy/channels/section_test.exs),
// less invalid UTF-8, which a JS string can't hold.
import { singleEmoji, searchEmoji, CURATED } from "../../assets/js/sidebar/emoji_picker.js";
import emojiData from "../../assets/js/sidebar/emoji_data.js";

// Playwright loads the data module through CommonJS interop, which wraps its
// default export once more than the picker's own import sees.
const DATA = (emojiData as any).groups ? emojiData : (emojiData as any).default;

const accept = [
  "🚀", "🦄", "\u2764\uFE0F", "\u2764",
  "👩\u200D💻", "👍🏽", "👩🏽\u200D\u2764\uFE0F\u200D💋\u200D👨🏿",
  "🇬🇧", "🇯🇵", "🏴\u{E0067}\u{E0062}\u{E0073}\u{E0063}\u{E0074}\u{E007F}", "🏳\uFE0F\u200D🌈",
  "#\uFE0F\u20E3", "1\uFE0F\u20E3",
];

const reject = [
  "ab", "#", "1", "é", "a🚀", "🚀🚀", "🚀 x",
  "🇬", "🇬🇧🇺",
  "\u{1F3FB}", "\uFE0F", "\u200D",
  "😀" + "\u0301".repeat(40),
  "", " ", " 🚀",
];

test.describe("singleEmoji", () => {
  for (const s of accept) {
    test(`accepts ${JSON.stringify(s)}`, () => expect(singleEmoji(s)).toBe(s));
  }
  for (const s of reject) {
    test(`rejects ${JSON.stringify(s)}`, () => expect(singleEmoji(s)).toBeNull());
  }

  test("the longest RGI emoji fits the 64-byte cap; one more combining mark over it doesn't", () => {
    const couple = "👩🏽\u200D\u2764\uFE0F\u200D💋\u200D👨🏿";
    expect(new TextEncoder().encode(couple).length).toBe(35);
    expect(singleEmoji("😀" + "\u0301".repeat(20))).toBe("😀" + "\u0301".repeat(20)); // 44 bytes, one grapheme
  });
});

test.describe("the emoji set", () => {
  const all = DATA.groups.flatMap((g: any) => g.emoji.map(([e]: string[]) => e));

  test("is every group of the full set, each emoji once, each one the server's single emoji too", () => {
    expect(DATA.groups.map((g: any) => g.name)).toEqual([
      "Smileys & Emotion", "People & Body", "Animals & Nature", "Food & Drink", "Travel & Places",
      "Activities", "Objects", "Symbols", "Flags",
    ]);
    expect(all.length).toBeGreaterThan(1900);
    expect(new Set(all).size).toBe(all.length);
    expect(all.filter((e: string) => singleEmoji(e) !== e)).toEqual([]);
  });

  test("the curated 32 lead as Suggested, each in the full set too, with keywords", () => {
    expect(CURATED).toHaveLength(32);
    for (const { e, k } of CURATED) {
      expect(all, e).toContain(e);
      expect(k.length, e).toBeGreaterThanOrEqual(3);
    }
  });
});

test.describe("searchEmoji", () => {
  test("matches names and keywords across the whole set, each word a prefix, any case", () => {
    expect(searchEmoji("taco")).toEqual(["🌮"]);
    expect(searchEmoji("flag japan")).toContain("🇯🇵");
    expect(searchEmoji("Flag JAP")).toContain("🇯🇵");
    expect(searchEmoji("flag japan")).not.toContain("🇫🇷");
    expect(searchEmoji("bug")).toContain("🐛");
    expect(searchEmoji("mexican")).toContain("🌮"); // a CLDR keyword, not in the name
  });

  test("the curated keywords still find their emoji", () => {
    expect(searchEmoji("release")).toEqual(expect.arrayContaining(["🚀", "🚢"]));
    expect(searchEmoji("deploy")).toContain("🚢");
  });

  test("an empty query is everything (null); nonsense is nothing", () => {
    expect(searchEmoji("")).toBeNull();
    expect(searchEmoji("  ")).toBeNull();
    expect(searchEmoji("zzzqx")).toEqual([]);
  });

  test("a query with no letters or digits is nothing, not everything", () => {
    for (const q of ["!!", "🦄🦄", "🦄", " - "]) expect(searchEmoji(q), q).toEqual([]);
  });
});

test.describe("the generated data", () => {
  test("opens with the licence notice as a legal comment, which a minified bundle keeps", () => {
    const src = readFileSync(new URL("../../assets/js/sidebar/emoji_data.js", import.meta.url), "utf8");
    expect(src.startsWith("/*! emojibase-data ")).toBe(true);
    expect(src).toContain("Copyright (c) 2017-2019 Miles Johnson | @license MIT");
    expect(src).toContain("Unicode License v3");
  });
});
