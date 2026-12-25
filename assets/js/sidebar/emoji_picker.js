// The section editor's emoji picker: one `popover="auto"` element in the
// layout (#sidebar-emoji-picker, phx-update="ignore"), built on first open and
// anchored under the editor's icon slot. Top layer, so the scrolling sidebar
// can't clip it, and it may be wider than the sidebar.
//
// A search field (focused on open), a grid of curated emoji that the search
// filters by keyword, and "Use this emoji" when the field holds exactly one
// emoji typed, pasted or from the OS picker. Remove icon clears it.
//
// Keys: ↓ from the search into the grid, arrows through it (↑ from the first
// row back to the search), Home/End, Enter or Space to pick, Enter in the
// search picks "Use this emoji" or the first match, Tab cycles inside, Esc
// closes.
//
// The popover's `toggle` event is the only close signal: a light dismiss onto
// a spot that can't take focus fires no focusout. Closes the picker makes
// itself (`hide(reason)`) stay quiet; the user's (Esc, a press outside) go to
// `onDismiss("esc" | "light")`, with `lastDown` the pressed element.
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

// The curated emoji whose keyword starts with `query` (any case); all of them
// for an empty one.
export function filterCurated(query) {
  const q = (query || "").trim().toLowerCase()
  if (q === "") return CURATED
  return CURATED.filter(({k}) => k.some(word => word.startsWith(q)))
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
    this.onMove = () => {
      cancelAnimationFrame(this.frame)
      this.frame = requestAnimationFrame(() => this.place())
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
    this.current = current || ""
    this.search.value = ""
    this.error.textContent = ""
    this.remove.hidden = !this.current
    for (const cell of this.cells) cell.setAttribute("aria-pressed", String(cell.dataset.emoji === this.current))
    this.filter()
    try {
      this.root.showPopover({source: anchor})
    } catch {
      this.root.showPopover()
    }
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
    this.grid = el("div", {role: "group", "aria-label": "Suggested emoji", class: "emoji-grid mt-2 grid grid-cols-8 gap-0.5"})
    this.cells = CURATED.map(({e, k}) => {
      const cell = el("button", {
        type: "button",
        tabindex: "-1",
        "data-emoji": e,
        "aria-label": k[0],
        title: k[0],
        class: "emoji-cell font-emoji flex size-8 cursor-pointer items-center justify-center rounded-md text-[18px] leading-none",
      }, e)
      this.grid.append(cell)
      return cell
    })
    this.use = el("button", {
      type: "button",
      class: "emoji-use mt-2 flex w-full cursor-pointer items-center gap-2 rounded-md px-2 py-1.5 text-left",
    })
    this.useGlyph = el("span", {class: "font-emoji text-[18px] leading-none", "aria-hidden": "true"})
    this.use.append(this.useGlyph, el("span", {class: "flex-1"}, "Use this emoji"), el("kbd", {class: "text-[11px] opacity-60", "aria-hidden": "true"}, "↵"))
    this.none = el("p", {"aria-live": "polite", class: "px-1 pt-2 text-xs text-base-content/60 empty:hidden"})
    this.remove = el("button", {type: "button", "data-remove": "", class: "emoji-remove cursor-pointer rounded px-1 py-0.5 text-xs"}, "Remove icon")
    const hint = el("span", {class: "ml-auto text-[11px] text-base-content/60"}, "All emoji: ")
    hint.append(el("span", {class: "kbd-mac"}, "⌃⌘Space"), el("span", {class: "kbd-other"}, "Win + ."))
    const foot = el("div", {class: "mt-2 flex items-center gap-2 border-t border-base-300 px-1 pt-1.5"})
    foot.append(this.remove, hint)
    this.root.replaceChildren(this.search, this.error, this.grid, this.use, this.none, foot)
    this.built = true
  }

  visibleCells() { return this.cells.filter(c => !c.hidden && !this.grid.hidden) }

  filter() {
    const value = this.search.value.trim()
    this.error.textContent = ""
    const emoji = singleEmoji(value)
    this.use.hidden = !emoji
    this.grid.hidden = !!emoji
    this.useGlyph.textContent = emoji || ""
    this.use.setAttribute("aria-label", emoji ? `Use ${emoji}` : "Use this emoji")
    let shown = 0
    if (!emoji) {
      const matches = new Set(filterCurated(value).map(c => c.e))
      for (const cell of this.cells) {
        cell.hidden = !matches.has(cell.dataset.emoji)
        if (!cell.hidden) shown++
      }
    }
    this.none.textContent = !emoji && shown === 0 ? "No match. Type or paste the emoji itself." : ""
    this.rove(this.visibleCells()[0])
  }

  // One Tab stop for the grid: the cell last moved to.
  rove(cell) {
    for (const c of this.cells) c.tabIndex = c === cell ? 0 : -1
  }

  focusCell(cell) {
    if (!cell) return
    this.rove(cell)
    cell.focus()
  }

  click(e) {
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

  key(e) {
    // Enter or arrows while an IME is composing belong to the IME
    if (e.isComposing) return
    const cells = this.visibleCells()
    const at = cells.indexOf(e.target)
    const inSearch = e.target === this.search

    switch (e.key) {
      case "Escape":
        this.escaped = true
        if (this.isOpen()) this.root.hidePopover()
        break
      case "Enter":
        if (!inSearch) return
        if (!this.use.hidden) this.pick(this.useGlyph.textContent)
        else if (cells[0]) this.pick(cells[0].dataset.emoji)
        break
      case "ArrowDown":
        if (inSearch) {
          if (!this.use.hidden) this.use.focus()
          else this.focusCell(cells[0])
        } else if (at >= 0) {
          this.focusCell(cells[at + COLUMNS] || cells[at])
        } else return
        break
      case "ArrowUp":
        if (at >= COLUMNS) this.focusCell(cells[at - COLUMNS])
        else if (at >= 0 || e.target === this.use) this.search.focus()
        else return
        break
      case "ArrowRight":
        if (at < 0) return
        this.focusCell(cells[Math.min(at + 1, cells.length - 1)])
        break
      case "ArrowLeft":
        if (at < 0) return
        this.focusCell(cells[Math.max(at - 1, 0)])
        break
      case "Home":
        if (at < 0) return
        this.focusCell(cells[0])
        break
      case "End":
        if (at < 0) return
        this.focusCell(cells[cells.length - 1])
        break
      case "Tab": {
        // focus stays inside: search → grid (or Use) → Remove → search
        const stops = [this.search]
        if (!this.use.hidden) stops.push(this.use)
        else {
          const roving = cells.find(c => c.tabIndex === 0) || cells[0]
          if (roving) stops.push(roving)
        }
        if (!this.remove.hidden) stops.push(this.remove)
        const from = stops.findIndex(s => s === e.target || (s.dataset.emoji && at >= 0))
        const next = stops[(from + (e.shiftKey ? -1 : 1) + stops.length) % stops.length]
        next.focus()
        break
      }
      default:
        return
    }
    e.preventDefault()
    e.stopPropagation()
  }
}
