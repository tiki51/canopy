import { test, expect } from "@playwright/test";
// The palette's matcher has no DOM access, so it runs here in Node: the repo
// has no JS unit runner (see composer-tokens.spec.ts).
import { score, rank, tokenScore, commandPhrase, EXACT, PREFIX, BOUNDARY, SUBSTRING, SUBSEQUENCE } from "../../assets/js/command_palette/match.js";
import { commands } from "../../assets/js/command_palette/commands.js";

const channel = (id: string, name: string, repo: string, extra: Record<string, unknown> = {}) => ({
  key: `channel:${id}`,
  channelId: id,
  repoId: repo,
  fields: [name, repo, `${repo}/${name}`],
  name,
  ...extra,
});

test.describe("command palette matcher", () => {
  test("exact beats prefix beats word start beats substring beats letters in order", () => {
    expect(tokenScore("pay", "pay")).toBe(EXACT);
    expect(tokenScore("pay", "payments")).toBe(PREFIX);
    expect(tokenScore("pay", "card-payments")).toBe(BOUNDARY);
    expect(tokenScore("pay", "repay")).toBe(SUBSTRING);
    const loose = tokenScore("pay", "p-a-y")!;
    expect(loose).toBeGreaterThanOrEqual(SUBSEQUENCE);
    expect(loose).toBeLessThan(SUBSTRING);
    // letters that sit together score higher than scattered ones
    expect(tokenScore("pay", "pa-y")!).toBeGreaterThan(loose);
    expect(score("PAY", ["Payments"])).toBe(PREFIX);
    // letters in order count in the name only, not in a role or keywords
    expect(score("pay", ["copywriter", "Writes product, marketing, and interface copy"])).toBeNull();
    expect(score("pay", ["p-a-y", "anything"])).toBe(SUBSEQUENCE);
    expect(score("eng", ["backend", "Backend engineer"])).toBe(BOUNDARY);
  });

  test("no match is null, and every token must match some field", () => {
    expect(tokenScore("xyz", "payments")).toBeNull();
    expect(score("xyz", ["payments", "acme"])).toBeNull();

    const items = [channel("1", "payment-retries", "acme"), channel("2", "payments-api", "billing")];
    expect(rank(items, "acme pay").map(r => r.item.name)).toEqual(["payment-retries"]);
    expect(rank(items, "pay").map(r => r.item.name)).toEqual(["payment-retries", "payments-api"]);
    expect(rank(items, "acme/pay").map(r => r.item.name)).toEqual(["payment-retries"]);
  });

  test("a recent item outranks a slightly better match; archived and the current channel sink", () => {
    const items = [channel("1", "card-payments", "acme"), channel("2", "repay-flow", "acme")];
    // word start (600) beats substring (400)...
    expect(rank(items, "pay")[0].item.name).toBe("card-payments");
    // ...until the substring match was visited last
    expect(rank(items, "pay", { recents: ["channel:2"] })[0].item.name).toBe("repay-flow");

    // a prefix match (800) that is archived falls below a word-start one (600)
    const archived = [channel("3", "pay-v1", "acme", { archived: true }), channel("4", "card-pay", "acme")];
    expect(rank(archived, "pay")[0].item.name).toBe("card-pay");

    const here = [channel("5", "payments", "acme"), channel("6", "payroll", "acme")];
    expect(rank(here, "pay", { context: { channel_id: "5" } })[0].item.name).toBe("payroll");

    // cards waiting and the current repository lift a row
    const busy = [channel("7", "pay-a", "acme"), channel("8", "pay-b", "other")];
    expect(rank(busy, "pay", { badges: { "8": [0, 0, 1] } })[0].item.name).toBe("pay-b");
    expect(rank(busy, "pay", { context: { repo_id: "other" } })[0].item.name).toBe("pay-b");
  });

  test("a command's phrase, past its \"Channel: \" prefix, outranks a match on an agent's role", () => {
    expect(commandPhrase("Channel: check in")).toBe("check in");
    expect(commandPhrase("New channel")).toBeNull();

    const command = (label: string) => ({ key: `cmd:${label}`, fields: [label], phrase: commandPhrase(label), name: label });
    const agent = (id: string, name: string, role: string) => ({ key: `agent:${id}`, fields: [name, role, "Engineering"], name });
    const checkIn = command("Channel: check in");
    const roleMatch = agent("1", "dmowner-x1", "Checks in on Claude Code");

    // the role scores a prefix and a word start (1,400); the phrase counts as exact (2,000)
    expect(rank([roleMatch, checkIn], "check in").map(r => r.item.name)).toEqual(["Channel: check in", "dmowner-x1"]);
    // even when the agent was visited last
    expect(rank([roleMatch, checkIn], "check in", { recents: ["agent:1"] })[0].item.name).toBe("Channel: check in");
    // two words inside a longer phrase count too
    const showHide = command("Channel: show or hide the details");
    expect(rank([agent("3", "dmowner-x3", "Shows or hides panels"), showHide], "show or")[0].item.name).toBe(showHide.name);
    expect(rank([showHide], "show or")[0].score).toBe(2 * EXACT);
    // the words out of order, or part of one, get no boost
    expect(rank([roleMatch, checkIn], "in check")[0].item.name).toBe("dmowner-x1");
    expect(rank([roleMatch, checkIn], "chec in")[0].item.name).toBe("dmowner-x1");
    // one word gets no boost: the channel or agent being typed stays first
    expect(rank([checkIn, channel("4", "infra", "r")], "in", { context: { repo_id: "r" } })[0].item.name).toBe("infra");
    expect(rank([roleMatch, checkIn], "check")[0].item.name).toBe("dmowner-x1");
    expect(rank([checkIn], "check")[0].score).toBe(BOUNDARY);
    // a label with no prefix has no phrase, so nothing changes for it
    expect(rank([command("New channel")], "channel")[0].score).toBe(BOUNDARY);
  });

  test("\"check in\" puts Check in first, then the cadence commands in catalog order", () => {
    const ctx = { path: "/channels/ch_1", repos: [], playbooks: [], channel: { id: "ch_1", kind: "channel", archived: false } };
    const items = commands(ctx).map(c => ({ key: `cmd:${c.id}`, fields: [c.label, ...(c.keywords || [])], phrase: commandPhrase(c.label), name: c.label }));
    const ranked = rank(items, "check in");
    expect(ranked.slice(0, 4).map(r => r.item.name)).toEqual([
      "Channel: check in",
      "Channel: check in every 5 minutes",
      "Channel: check in every 15 minutes",
      "Channel: check in every hour",
    ]);
    expect(rank(items, "check in every 5")[0].item.name).toBe("Channel: check in every 5 minutes");
    // the whole phrase, or the whole label, outranks a recent command that only holds it
    for (const recent of ["cmd:check-in-every-5m", "cmd:check-in-off"]) {
      expect(rank(items, "check in", { recents: [recent] })[0].item.name).toBe("Channel: check in");
      expect(rank(items, "Channel: check in", { recents: [recent] })[0].item.name).toBe("Channel: check in");
    }
    // a recent one still wins among partial matches
    expect(rank(items, "check in every", { recents: ["cmd:check-in-every-1h"] })[0].item.name).toBe("Channel: check in every hour");
    expect(rank(items, "stop checking in")[0].item.name).toBe("Channel: stop checking in");
    expect(rank(items, "cadence").map(r => r.item.name)).toEqual(expect.arrayContaining(["Channel: stop checking in"]));
  });

  test("an empty query keeps every item, recents first, then in order", () => {
    const items = [channel("1", "a", "r"), channel("2", "b", "r"), channel("3", "c", "r")];
    expect(rank(items, "").map(r => r.item.name)).toEqual(["a", "b", "c"]);
    expect(rank(items, "  ", { recents: ["channel:3"] }).map(r => r.item.name)).toEqual(["c", "a", "b"]);
  });

  test("2,000 items rank in under 10 ms", () => {
    const words = ["payment", "retries", "api", "onboarding", "billing", "search", "cache", "login"];
    const items = Array.from({ length: 2000 }, (_, i) =>
      channel(String(i), `${words[i % 8]}-${words[(i * 3) % 8]}-${i}`, `repo-${i % 17}`),
    );
    rank(items, "warm up");
    const runs = 5;
    const start = performance.now();
    for (let i = 0; i < runs; i++) rank(items, "pay ret");
    expect((performance.now() - start) / runs).toBeLessThan(10);
  });

  test("commands are listed only where they can run", () => {
    const ids = (ctx: Record<string, unknown>) => commands({ path: "/agents", repos: [], playbooks: [], ...ctx }).map(c => c.id);

    const outside = ids({});
    expect(outside).toContain("go-settings");
    expect(outside).not.toContain("go-agents");
    expect(outside).not.toContain("stop-all");
    expect(outside).not.toContain("resume-engines");
    expect(ids({ paused: true })).toContain("resume-engines");

    const inChannel = ids({ path: "/channels/ch_1", channel: { id: "ch_1", kind: "channel", archived: false } });
    expect(inChannel).toEqual(expect.arrayContaining(["stop-all", "members", "brief", "library", "check-in"]));
    expect(inChannel).toEqual(expect.arrayContaining(["check-in-every-5m", "check-in-every-15m", "check-in-every-1h", "check-in-off"]));
    expect(inChannel.indexOf("check-in")).toBeLessThan(inChannel.indexOf("check-in-every-5m"));
    expect(ids({ path: "/channels/ch_3", channel: { id: "ch_3", kind: "channel", archived: true } })).not.toContain("check-in-off");

    const inDm = ids({ path: "/channels/ch_2", channel: { id: "ch_2", kind: "dm", archived: false } });
    expect(inDm).toContain("stop-all");
    expect(inDm).toContain("check-in");
    expect(inDm).toContain("check-in-every-15m");
    expect(inDm).not.toContain("members");

    // the desktop notifications switch: the wording follows this browser's state
    expect(ids({ notify: "on" })).toContain("notify-off");
    expect(ids({ notify: "on" })).not.toContain("notify-on");
    expect(ids({ notify: "off" })).toContain("notify-on");
    expect(ids({ notify: "blocked" })).toContain("notify-on");
    expect(ids({ notify: "unsupported" })).not.toContain("notify-on");
    expect(outside.filter(id => id.startsWith("notify-"))).toEqual([]);

    const archived = ids({ path: "/channels/ch_3", channel: { id: "ch_3", kind: "channel", archived: true } });
    expect(archived).not.toContain("stop-all");
    expect(archived).not.toContain("check-in");
    expect(archived).toContain("changes");

    // the open channel's place in the sidebar: archive it, or move it to one of its project's sections
    expect(inChannel).toContain("archive-channel");
    expect(inChannel).not.toContain("move-to-section");
    const sections = [{ id: "sec_1", name: "Releases" }];
    expect(ids({ path: "/channels/ch_1", channel: { id: "ch_1", kind: "channel", archived: false }, sections })).toContain("move-to-section");
    expect(ids({ path: "/channels/ch_2", channel: { id: "ch_2", kind: "dm", archived: false }, sections })).not.toContain("archive-channel");
    expect(ids({ path: "/channels/ch_2", channel: { id: "ch_2", kind: "dm", archived: false }, sections })).not.toContain("move-to-section");
    expect(ids({ path: "/agents", sections })).not.toContain("archive-channel");
    // an archived channel has nothing to archive
    expect(ids({ path: "/channels/ch_3", channel: { id: "ch_3", kind: "channel", archived: true }, sections })).not.toContain("archive-channel");

    const perRepo = commands({
      path: "/agents",
      repoId: "r2",
      repos: [{ id: "r1", name: "acme" }, { id: "r2", name: "billing" }],
      playbooks: [{ id: "pb1", name: "bug-fix" }],
    });
    const labels = perRepo.map(c => c.label);
    expect(labels.indexOf("New channel in billing")).toBeLessThan(labels.indexOf("New channel in acme"));
    expect(perRepo.find(c => c.label === "Start playbook: bug-fix")!.action).toEqual({ navigate: "/playbooks/pb1/start" });
  });
});
