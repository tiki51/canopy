import { test, expect } from "@playwright/test";
// The picker's pure parts run here in Node, like composer-tokens.spec.ts: the
// repo has no JS unit runner. The vectors are the ones the server's
// Canopy.Channels.Section tests use (test/canopy/channels/section_test.exs),
// less invalid UTF-8, which a JS string can't hold.
import { singleEmoji, filterCurated, CURATED } from "../../assets/js/sidebar/emoji_picker.js";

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

test.describe("filterCurated", () => {
  test("has the brief's 32, each with keywords", () => {
    expect(CURATED).toHaveLength(32);
    for (const { e, k } of CURATED) {
      expect(singleEmoji(e), e).toBe(e);
      expect(k.length, e).toBeGreaterThanOrEqual(3);
    }
  });

  test("matches a keyword prefix, any case; empty is everything", () => {
    expect(filterCurated("bug").map(c => c.e)).toEqual(["🐛"]);
    expect(filterCurated("Ship").map(c => c.e)).toEqual(["🚀", "🚢"]);
    expect(filterCurated("  ")).toHaveLength(32);
    expect(filterCurated("zzz")).toEqual([]);
  });
});
