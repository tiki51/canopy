// The section editor's emoji picker: one `popover="auto"` element in the
// layout (#sidebar-emoji-picker, phx-update="ignore"), built on first open and
// anchored under the editor's icon slot. Top layer, so the scrolling sidebar
// can't clip it, and it may be wider than the sidebar.
//
// A search field (focused on open), a row of group tabs, and a scrolling
// panel: the curated "Suggested" emoji, then every standard emoji by Unicode
// group (emoji_data.js, vendored). The search matches names and keywords
// across the whole set; "Use this emoji" appears when the field holds exactly
// one emoji typed, pasted or from the OS picker. Remove icon clears it. The
// cells are built once, on first open; a search only hides and shows them.
//
// Keys: ↓ from the search into the grid, arrows through it and across its
// groups (↑ from the first row back to the search), Home/End, Enter or Space
// to pick, Enter in the search picks "Use this emoji" or the first match,
// ←/→ along the tabs and ↓ into a tab's group, Tab cycles inside (search, the
// current group's tab, grid, Remove), Esc closes.
//
// The popover's `toggle` event is the only close signal: a light dismiss onto
// a spot that can't take focus fires no focusout. Closes the picker makes
// itself (`hide(reason)`) stay quiet; the user's (Esc, a press outside) go to
// `onDismiss("esc" | "light")`, with `lastDown` the pressed element.
import DATA from "./emoji_data.js"

export const CURATED = [
  {e: "🚀", k: ["rocket", "launch", "release", "ship"]},
  {e: "🐛", k: ["bug", "defect", "issue"]},
  {e: "🎨", k: ["design", "art", "palette", "style"]},
  {e: "🧪", k: ["test", "experiment", "lab", "qa"]},
  {e: "📦", k: ["package", "box", "build", "dependency"]},
  {e: "🔧", k: ["wrench", "fix", "tool", "config"]},
  {e: "🛠️", k: ["tools", "build", "maintenance", "hammer"]},
  {e: "⚙️", k: ["gear", "settings", "config", "ops"]},
  {e: "📚", k: ["books", "docs", "library", "learn"]},
  {e: "📝", k: ["note", "memo", "write", "draft"]},
  {e: "💡", k: ["idea", "bulb", "tip", "research"]},
  {e: "🔥", k: ["fire", "hot", "urgent", "incident"]},
  {e: "⭐", k: ["star", "favourite", "favorite", "important"]},
  {e: "✅", k: ["done", "check", "complete", "tasks"]},
  {e: "🚧", k: ["wip", "construction", "progress", "blocked"]},
  {e: "🔒", k: ["lock", "security", "private", "auth"]},
  {e: "🌐", k: ["web", "globe", "network", "internet"]},
  {e: "📱", k: ["mobile", "phone", "app", "ios", "android"]},
  {e: "🖥️", k: ["desktop", "computer", "screen", "frontend"]},
  {e: "🗄️", k: ["database", "cabinet", "storage", "archive"]},
  {e: "📈", k: ["chart", "growth", "metrics", "analytics"]},
  {e: "💬", k: ["chat", "talk", "discussion", "support"]},
  {e: "🤖", k: ["robot", "bot", "agent", "ai"]},
  {e: "🧠", k: ["brain", "think", "ml", "planning"]},
  {e: "🎯", k: ["target", "goal", "focus", "aim"]},
  {e: "🗂️", k: ["folders", "dividers", "organize", "files"]},
  {e: "🏗️", k: ["construction", "infra", "architecture", "build"]},
  {e: "🧹", k: ["broom", "cleanup", "chore", "tidy"]},
  {e: "🚢", k: ["ship", "deploy", "release", "boat"]},
  {e: "🌴", k: ["palm", "canopy", "tropical", "holiday"]},
  {e: "🎉", k: ["party", "celebrate", "launch", "tada"]},
  {e: "❤️", k: ["heart", "love", "favourite", "health"]},
]

const COLUMNS = 8
// the server's limit (Section's @icon_max_bytes)
const MAX_BYTES = 64
const segmenter = globalThis.Intl && Intl.Segmenter ? new Intl.Segmenter(undefined, {granularity: "grapheme"}) : null
const encoder = new TextEncoder()

// `s` if it is exactly one emoji grapheme, else null. The server decides
// (Canopy.Channels.Section); this only says when to offer "Use this emoji".
// Without Intl.Segmenter only the leading check runs, and the server refuses
// the rest.
export function singleEmoji(s) {
  if (!s || /\s/.test(s) || encoder.encode(s).length > MAX_BYTES) return null
  if (segmenter && [...segmenter.segment(s)].length !== 1) return null
  const pictographic = /^(?:\p{Extended_Pictographic}|\p{Regional_Indicator}{2})/u.test(s)
  const keycap = /^[0-9#*]\uFE0F?\u20E3$/u.test(s)
  return pictographic || keycap ? s : null
}

// What a search reads: an entry's name and keywords as words, with the
// curated set's own keywords ("release" for 🚀) folded in.
const words = s => s.toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean)
let index = null
function searchIndex() {
  if (index) return index
  const extra = new Map(CURATED.map(({e, k}) => [e, k.join(" ")]))
  index = []
  for (const group of DATA.groups) {
    for (const [e, name, keywords] of group.emoji) {
      index.push({e, hay: ` ${words(`${name} ${keywords} ${extra.get(e) || ""}`).join(" ")} `})
    }
  }
  return index
}

// The emoji, in Unicode order, that have a word starting with each of the
// query's words (any case): "flag jap" is 🇯🇵. Null for an empty query, which
// shows everything; none for one with no words ("!!", "🦄🦄").
export function searchEmoji(query) {
  if (!query || !query.trim()) return null
  const terms = words(query)
  if (terms.length === 0) return []
  return searchIndex().filter(({hay}) => terms.every(t => hay.includes(` ${t}`))).map(({e}) => e)
}

// The newest emoji may be missing from the system font, and would show as
// boxes or as their parts side by side, so each emoji version from 13.0 on is
// tried once, with its first emoji, on a canvas: drawn in colour, one emoji
// wide. A platform whose font draws none in colour shows them all.
function drawableVersions() {
  const versions = new Map()
  for (const group of DATA.groups) {
    for (const [e, , , version] of group.emoji) if (version && !versions.has(version)) versions.set(version, e)
  }
  const ctx = document.createElement("canvas").getContext("2d", {willReadFrequently: true})
  if (!ctx) return () => true
  ctx.canvas.width = ctx.canvas.height = 40
  // .font-emoji's stack (app.css)
  ctx.font = `20px "Apple Color Emoji", "Segoe UI Emoji", "Noto Color Emoji", sans-serif`
  ctx.textBaseline = "top"
  ctx.fillStyle = "#000"
  const base = ctx.measureText("😀").width
  const colour = e => {
    ctx.clearRect(0, 0, 40, 40)
    ctx.fillText(e, 0, 0)
    const px = ctx.getImageData(0, 0, 40, 40).data
    for (let i = 0; i < px.length; i += 4) if (px[i + 3] && (px[i] !== px[i + 1] || px[i + 1] !== px[i + 2])) return true
    return false
  }
  if (!colour("😀")) return () => true
  const ok = new Map([...versions].map(([v, e]) => [v, colour(e) && ctx.measureText(e).width < base * 1.5]))
  return version => !version || ok.get(version) !== false
}

export default class EmojiPicker {
  // onPick(icon) returns a Promise of {ok, error}: "" is Remove icon. On ok
  // the picker closes (the caller has moved focus first); on an error it
  // stays open and says why.
  constructor(root, {onPick, onDismiss}) {
    this.root = root
    this.onPick = onPick
    this.onDismiss = onDismiss
    this.built = false
    this.pending = null
    this.escaped = false
    this.busy = false
    this.gen = 0
    this.anchor = null
    this.lastDown = null

    this.handlers = {
      keydown: e => this.key(e),
      click: e => this.click(e),
      input: () => this.filter(),
      toggle: e => this.toggled(e),
    }
    for (const [type, fn] of Object.entries(this.handlers)) root.addEventListener(type, fn)
    this.onDown = e => { this.lastDown = e.target }
    this.onMove = e => {
      // the panel's own scrolling doesn't move the picker
      if (e && e.target instanceof Node && this.root.contains(e.target)) return
      cancelAnimationFrame(this.frame)
      this.frame = requestAnimationFrame(() => this.place())
    }
    this.onScroll = () => {
      cancelAnimationFrame(this.scrollFrame)
      this.scrollFrame = requestAnimationFrame(() => this.markTab())
    }
  }

  destroy() {
    this.hide("self")
    this.detach()
    for (const [type, fn] of Object.entries(this.handlers)) this.root.removeEventListener(type, fn)
  }

  isOpen() { return this.root.matches(":popover-open") }

  contains(el) { return !!el && this.root.contains(el) }

  open({anchor, current}) {
    if (!this.built) this.build()
    if (this.isOpen()) this.hide("self")
    this.gen++
    // a save from an earlier opening may still be in flight: `gen` drops its
    // result, so this opening takes picks at once
    this.busy = false
    this.root.removeAttribute("aria-busy")
    this.pending = null
    this.escaped = false
    this.lastDown = null
    this.anchor = anchor
    for (const cell of this.pressed || []) cell.setAttribute("aria-pressed", "false")
    this.current = current || ""
    this.pressed = this.cells.filter(cell => cell.dataset.emoji === this.current)
    for (const cell of this.pressed) cell.setAttribute("aria-pressed", "true")
    this.search.value = ""
    this.error.textContent = ""
    this.remove.hidden = !this.current
    try {
      this.root.showPopover({source: anchor})
    } catch {
      this.root.showPopover()
    }
    // shown first: the current tab is read from the laid-out groups
    this.filter()
    anchor.setAttribute("aria-expanded", "true")
    document.addEventListener("pointerdown", this.onDown, true)
    document.addEventListener("scroll", this.onMove, true)
    window.addEventListener("resize", this.onMove)
    this.place()
    this.search.focus()
  }

  // A close of our own: a pick, Remove, the editor closing.
  hide(reason = "self") {
    if (!this.isOpen()) return
    this.pending = reason
    this.root.hidePopover()
  }

  toggled(e) {
    if (e.newState !== "closed") return
    this.detach()
    if (this.anchor) this.anchor.setAttribute("aria-expanded", "false")
    const pending = this.pending
    const escaped = this.escaped
    this.pending = null
    this.escaped = false
    if (!pending && this.onDismiss) this.onDismiss(escaped ? "esc" : "light")
  }

  detach() {
    document.removeEventListener("pointerdown", this.onDown, true)
    document.removeEventListener("scroll", this.onMove, true)
    window.removeEventListener("resize", this.onMove)
    cancelAnimationFrame(this.frame)
  }

  // Under the slot, left edges aligned; above it when there isn't room, and
  // always inside the viewport.
  place() {
    if (!this.isOpen() || !this.anchor || !this.anchor.isConnected) return
    const rect = this.anchor.getBoundingClientRect()
    const w = this.root.offsetWidth, h = this.root.offsetHeight
    const vw = window.innerWidth, vh = window.innerHeight
    let left = Math.min(rect.left, vw - w - 4)
    let top = rect.bottom + 4
    if (top + h > vh - 4 && rect.top - h - 4 >= 4) top = rect.top - h - 4
    left = Math.max(4, left)
    top = Math.max(4, Math.min(top, vh - h - 4))
    this.root.style.left = `${left}px`
    this.root.style.top = `${top}px`
  }

  build() {
    const el = (tag, attrs = {}, text) => {
      const node = document.createElement(tag)
      for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, v)
      if (text) node.textContent = text
      return node
    }
    this.search = el("input", {
      type: "text",
      "aria-label": "Search emoji",
      placeholder: "Search, or type any emoji",
      autocomplete: "off",
      spellcheck: "false",
      class: "emoji-search input input-sm w-full",
    })
    this.error = el("p", {role: "alert", class: "px-1 pt-1 text-[11px] text-error empty:hidden"})

    const drawable = drawableVersions()
    const names = new Map()
    const groups = [{key: "suggested", name: "Suggested", icon: "⭐", emoji: null}, ...DATA.groups]
    for (const group of DATA.groups) for (const [e, name] of group.emoji) names.set(e, name)

    this.tabs = el("div", {role: "toolbar", "aria-label": "Emoji groups", class: "emoji-tabs mt-2 grid grid-cols-10"})
    this.scroller = el("div", {class: "emoji-scroll relative mt-1 overflow-y-auto overscroll-contain"})
    const frag = document.createDocumentFragment()
    this.cells = []
    this.groups = groups.map(({key, name, icon, emoji}) => {
      const entries = emoji
        ? emoji.filter(([, , , version]) => drawable(version))
        : CURATED.map(({e, k}) => [e, names.get(e) || k[0]])
      const section = el("section", {"data-group": key, class: "pb-1"})
      const heading = el("h3", {id: `emoji-group-${key}`, class: "px-1 pt-1.5 pb-1 text-[11px] font-semibold text-base-content/60"}, name)
      const grid = el("div", {role: "group", "aria-labelledby": heading.id, class: "emoji-grid grid grid-cols-8 gap-0.5"})
      const cells = entries.map(([e, label]) => {
        const cell = el("button", {
          type: "button",
          tabindex: "-1",
          "data-emoji": e,
          "aria-label": label,
          "aria-pressed": "false",
          title: label,
          class: "emoji-cell font-emoji flex size-8 cursor-pointer items-center justify-center rounded-md text-[18px] leading-none",
        }, e)
        grid.append(cell)
        this.cells.push(cell)
        return cell
      })
      section.append(heading, grid)
      frag.append(section)
      const tab = el("button", {
        type: "button",
        tabindex: "-1",
        "data-group-tab": key,
        "aria-label": name,
        title: name,
        class: "emoji-tab font-emoji flex h-7 cursor-pointer items-center justify-center rounded-md text-[15px] leading-none",
      }, icon)
      this.tabs.append(tab)
      return {key, section, tab, cells, shown: cells}
    })
    this.scroller.append(frag)
    this.scroller.addEventListener("scroll", this.onScroll, {passive: true})

    this.use = el("button", {
      type: "button",
      class: "emoji-use mt-2 flex w-full cursor-pointer items-center gap-2 rounded-md px-2 py-1.5 text-left",
    })
    this.useGlyph = el("span", {class: "font-emoji text-[18px] leading-none", "aria-hidden": "true"})
    this.use.append(this.useGlyph, el("span", {class: "flex-1"}, "Use this emoji"), el("kbd", {class: "text-[11px] opacity-60", "aria-hidden": "true"}, "↵"))
    this.none = el("p", {"aria-live": "polite", class: "px-1 pt-2 text-xs text-base-content/60 empty:hidden"})
    this.remove = el("button", {type: "button", "data-remove": "", class: "emoji-remove cursor-pointer rounded px-1 py-0.5 text-xs"}, "Remove icon")
    const hint = el("span", {class: "ml-auto text-[11px] text-base-content/60"}, "Skin tones: ")
    hint.append(el("span", {class: "kbd-mac"}, "⌃⌘Space"), el("span", {class: "kbd-other"}, "Win + ."))
    const foot = el("div", {class: "mt-1 flex items-center gap-2 border-t border-base-300 px-1 pt-1.5"})
    foot.append(this.remove, hint)
    this.root.replaceChildren(this.search, this.error, this.tabs, this.scroller, this.use, this.none, foot)
    this.built = true
  }

  // Hides what the search doesn't match, and the groups left empty (and,
  // while searching, Suggested, whose emoji are in their own groups too).
  filter() {
    const value = this.search.value.trim()
    this.error.textContent = ""
    const emoji = singleEmoji(value)
    this.use.hidden = !emoji
    this.tabs.hidden = this.scroller.hidden = !!emoji
    this.useGlyph.textContent = emoji || ""
    this.use.setAttribute("aria-label", emoji ? `Use ${emoji}` : "Use this emoji")
    const matches = emoji ? null : searchEmoji(value)
    const set = matches && new Set(matches)
    this.visible = []
    this.where = new Map()
    for (const group of this.groups) {
      const off = !!set && group.key === "suggested"
      group.shown = []
      for (const cell of group.cells) {
        const hidden = off || (!!set && !set.has(cell.dataset.emoji))
        if (cell.hidden !== hidden) cell.hidden = hidden
        if (!hidden) group.shown.push(cell)
      }
      const empty = group.shown.length === 0
      if (group.section.hidden !== empty) group.section.hidden = empty
      group.tab.disabled = empty
      if (!emoji) {
        group.shown.forEach((cell, i) => this.where.set(cell, [this.visible.length, i]))
        if (!empty) this.visible.push(group)
      }
    }
    this.none.textContent = !emoji && this.visible.length === 0 ? "No match. Type or paste the emoji itself." : ""
    this.scroller.scrollTop = 0
    this.rove(this.visibleCells()[0])
    this.markTab()
  }

  visibleCells() { return this.visible.flatMap(group => group.shown) }

  // One Tab stop for the grid: the cell last moved to.
  rove(cell) {
    if (this.roving) this.roving.tabIndex = -1
    this.roving = cell || null
    if (cell) cell.tabIndex = 0
  }

  focusCell(cell) {
    if (!cell) return
    this.rove(cell)
    cell.focus()
  }

  // And one for the tabs.
  roveTab(tab) {
    for (const group of this.groups) group.tab.tabIndex = group.tab === tab ? 0 : -1
  }

  // The tab of the group at the top of the panel, which is also the tabs' Tab
  // stop.
  markTab() {
    const top = this.scroller.scrollTop + 4
    let at = this.visible[0]
    for (const group of this.visible) if (group.section.offsetTop <= top) at = group
    for (const group of this.groups) {
      if (group === at) group.tab.setAttribute("aria-current", "true")
      else group.tab.removeAttribute("aria-current")
    }
    this.currentTab = at && at.tab
    this.roveTab(this.currentTab)
  }

  jump(key) {
    const group = this.visible.find(g => g.key === key)
    if (!group) return null
    this.scroller.scrollTop = group.section.offsetTop
    this.rove(group.shown[0])
    this.markTab()
    return group
  }

  click(e) {
    const tab = e.target.closest("[data-group-tab]")
    if (tab) { this.jump(tab.dataset.groupTab); return }
    const cell = e.target.closest("[data-emoji]")
    if (cell) { this.pick(cell.dataset.emoji); return }
    if (e.target.closest(".emoji-use")) { this.pick(this.useGlyph.textContent); return }
    if (e.target.closest("[data-remove]")) this.pick("")
  }

  async pick(icon) {
    if (this.busy) return
    const gen = this.gen
    this.busy = true
    this.root.setAttribute("aria-busy", "true")
    let result
    try {
      result = await this.onPick(icon)
    } finally {
      // a reopening has already cleared it, and may have a save of its own
      if (gen === this.gen) {
        this.busy = false
        this.root.removeAttribute("aria-busy")
      }
    }
    if (gen !== this.gen || !this.isOpen()) return
    if (result && result.ok === false) {
      this.error.textContent = result.error || "That icon could not be saved."
      this.search.focus()
    } else {
      this.hide("pick")
    }
  }

  // The cell below (or above) in the grid: the same column, and past the
  // last (or first) row of a group, the same column of the next (or
  // previous) one, or its last cell when that row is shorter.
  below(cell, step) {
    const [g, i] = this.where.get(cell)
    const cells = this.visible[g].shown
    const col = i % COLUMNS
    if (step > 0) {
      if (i + COLUMNS < cells.length) return cells[i + COLUMNS]
      if (Math.floor(i / COLUMNS) < Math.floor((cells.length - 1) / COLUMNS)) return cells[cells.length - 1]
      const next = this.visible[g + 1]
      return next ? next.shown[Math.min(col, next.shown.length - 1)] : cell
    }
    if (i >= COLUMNS) return cells[i - COLUMNS]
    const prev = this.visible[g - 1]
    if (!prev) return null
    const last = prev.shown.length - 1
    return prev.shown[Math.min(last - (last % COLUMNS) + col, last)]
  }

  key(e) {
    // Enter or arrows while an IME is composing belong to the IME
    if (e.isComposing) return
    const inSearch = e.target === this.search
    const inCell = this.where && this.where.has(e.target)
    const tab = e.target.closest && e.target.closest("[data-group-tab]")

    switch (e.key) {
      case "Escape":
        this.escaped = true
        if (this.isOpen()) this.root.hidePopover()
        break
      case "Enter":
        if (!inSearch) return
        if (!this.use.hidden) this.pick(this.useGlyph.textContent)
        else if (this.visible[0]) this.pick(this.visible[0].shown[0].dataset.emoji)
        break
      case "ArrowDown":
        if (inSearch) {
          if (!this.use.hidden) this.use.focus()
          else this.focusCell(this.visibleCells()[0])
        } else if (inCell) {
          this.focusCell(this.below(e.target, 1))
        } else if (tab) {
          // into that group, at its first cell
          const group = this.jump(tab.dataset.groupTab)
          if (group) this.focusCell(group.shown[0])
        } else return
        break
      case "ArrowUp":
        if (inCell) {
          const up = this.below(e.target, -1)
          if (up) this.focusCell(up)
          else this.search.focus()
        } else if (e.target === this.use) this.search.focus()
        else return
        break
      case "ArrowRight":
      case "ArrowLeft": {
        const step = e.key === "ArrowRight" ? 1 : -1
        if (tab) {
          const tabs = this.visible.map(g => g.tab)
          const next = tabs[Math.max(0, Math.min(tabs.indexOf(tab) + step, tabs.length - 1))]
          this.roveTab(next)
          next.focus()
        } else if (inCell) {
          const cells = this.visibleCells()
          this.focusCell(cells[Math.max(0, Math.min(cells.indexOf(e.target) + step, cells.length - 1))])
        } else return
        break
      }
      case "Home":
      case "End": {
        if (!inCell) return
        const cells = this.visibleCells()
        this.focusCell(e.key === "Home" ? cells[0] : cells[cells.length - 1])
        break
      }
      case "Tab": {
        // focus stays inside: search → tabs → grid (or Use) → Remove → search
        const stops = [this.search]
        if (!this.use.hidden) stops.push(this.use)
        else if (this.visible.length) {
          stops.push(this.currentTab || this.visible[0].tab)
          stops.push(this.roving || this.visible[0].shown[0])
        }
        if (!this.remove.hidden) stops.push(this.remove)
        const from = inCell ? stops.indexOf(this.roving) : tab ? stops.findIndex(s => s.dataset.groupTab) : stops.indexOf(e.target)
        stops[(from + (e.shiftKey ? -1 : 1) + stops.length) % stops.length].focus()
        break
      }
      default:
        return
    }
    e.preventDefault()
    e.stopPropagation()
  }
}
