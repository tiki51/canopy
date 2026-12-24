// The assistant's bubble and window (CanopyWeb.AssistantLive, a sticky
// LiveView that lives through every live navigation).
//
// - The page's screen: every page pushes "canopy:screen" (CanopyWeb.Nav and
//   CanopyWeb.AssistantScreen); a sticky LiveView never sees its parent's
//   assigns, so the screen hops through the browser. Repeats are dropped. The
//   page's first push can land before this hook mounts, so app.js keeps the
//   last one in window.__canopyScreen and it is pushed on mount.
// - Open state across full page loads: {open, session_id} in
//   sessionStorage["canopy:pa"], per tab, read from data-open/data-session on
//   #pa-state (a child, so LiveView's own data-* syncing never fights us).
//   app.js passes it to mount through the socket's params.
// - ⌘J (Ctrl+J elsewhere) opens or closes the window from anywhere, and
//   brings a tucked bubble back. Ignored while a modal dialog is open.
// - "canopy:pa-open" on window ({id} or nothing) opens the window on a
//   session, or on a new one: ⌘K, Search and "Ask the assistant" send it.
// - "canopy:pa-tuck" tucks the bubble into a pill at the edge; it stays tucked
//   (localStorage["canopy:pa-tucked"]) until ⌘J or a click on the pill.
// - Esc inside the window closes the switcher, then the window, and focus
//   goes back to the bubble.
// - The chat stream stays scrolled to the bottom unless the reader scrolled up.
const STATE_KEY = "canopy:pa"
const TUCK_KEY = "canopy:pa-tucked"
const STICK = 48

const mac = () => document.documentElement.dataset.platform === "mac"

const modalOpen = () =>
  document.querySelector("dialog[open], #dm-picker, #library-picker, #changes-modal, #model-picker, #setup-dialog")

export function readState() {
  try {
    return JSON.parse(sessionStorage.getItem(STATE_KEY) || "null")
  } catch (_e) {
    return null
  }
}

const AssistantWindow = {
  mounted() {
    this.lastScreen = null
    this.stuck = true

    this.onScreen = e => this.pushScreen(e.detail)
    window.addEventListener("phx:canopy:screen", this.onScreen)
    if (window.__canopyScreen) this.pushScreen(window.__canopyScreen)

    this.onOpen = e => {
      const id = e.detail && e.detail.id
      this.untuck()
      this.pushEvent("open_session", id ? {id} : {})
    }
    window.addEventListener("canopy:pa-open", this.onOpen)

    this.onTuck = () => this.tuck()
    window.addEventListener("canopy:pa-tuck", this.onTuck)
    this.applyTuck()
    // A click on the tucked pill opens the window (the server toggles) and
    // brings the bubble back.
    this.el.addEventListener("click", e => {
      if (e.target.closest && e.target.closest("#pa-bubble")) this.untuck()
    })

    this.onKeydown = e => {
      if (e.key !== "j" && e.key !== "J") return
      if (e.isComposing || e.repeat || e.altKey || e.shiftKey) return
      if (mac() ? !e.metaKey || e.ctrlKey : !e.ctrlKey || e.metaKey) return
      if (modalOpen()) return
      e.preventDefault()
      this.untuck()
      this.pushEvent("toggle", {})
    }
    document.addEventListener("keydown", this.onKeydown)

    this.onWindowKeydown = e => {
      if (e.key !== "Escape" || e.defaultPrevented) return
      if (!e.target.closest || !e.target.closest("#pa-window")) return
      e.preventDefault()
      this.pushEvent("escape", {})
    }
    this.el.addEventListener("keydown", this.onWindowKeydown)

    this.handleEvent("pa:focus", ({to}) => {
      const target = document.getElementById(to)
      if (target) target.focus({preventScroll: true})
    })

    this.handleEvent("pa:bottom", () => {
      this.stuck = true
      this.toBottom()
    })

    this.saveState()
    this.watchStream()
    this.openFromUrl()
  },

  // `?pa=open` (DmController, for a DM link to the assistant) or `?pa=<id>`
  // (a session opened at /channels/:id) opens the window, then leaves the
  // address as it was without it.
  openFromUrl() {
    const url = new URL(window.location.href)
    const pa = url.searchParams.get("pa")
    if (!pa) return
    url.searchParams.delete("pa")
    window.history.replaceState(window.history.state, "", url.pathname + url.search + url.hash)
    this.untuck()
    this.pushEvent("open_session", pa === "open" ? {} : {id: pa})
  },

  updated() {
    this.saveState()
    this.watchStream()
    if (this.stuck) this.toBottom()
  },

  destroyed() {
    window.removeEventListener("phx:canopy:screen", this.onScreen)
    window.removeEventListener("canopy:pa-open", this.onOpen)
    window.removeEventListener("canopy:pa-tuck", this.onTuck)
    document.removeEventListener("keydown", this.onKeydown)
    if (this.resize) this.resize.disconnect()
  },

  pushScreen(screen) {
    if (!screen) return
    const json = JSON.stringify(screen)
    if (json === this.lastScreen) return
    this.lastScreen = json
    this.pushEvent("screen", screen)
  },

  saveState() {
    const state = this.el.querySelector("#pa-state")
    if (!state) return
    const value = {open: state.dataset.open === "true", session_id: state.dataset.session || null}
    try {
      sessionStorage.setItem(STATE_KEY, JSON.stringify(value))
    } catch (_e) {
      // storage full or blocked: the window just won't reopen after a reload
    }
  },

  // The stream is re-rendered while the window opens and closes; follow
  // whichever element is there now.
  watchStream() {
    const scroller = this.el.querySelector("#pa-scroll")
    if (scroller === this.scroller) return
    if (this.resize) this.resize.disconnect()
    this.scroller = scroller
    if (!scroller) return
    this.stuck = true
    scroller.addEventListener("scroll", () => {
      this.stuck = scroller.scrollHeight - scroller.scrollTop - scroller.clientHeight < STICK
    }, {passive: true})
    this.resize = new ResizeObserver(() => { if (this.stuck) this.toBottom() })
    const body = scroller.firstElementChild
    if (body) this.resize.observe(body)
    this.toBottom()
  },

  toBottom() {
    if (this.scroller) this.scroller.scrollTo({top: this.scroller.scrollHeight, behavior: "instant"})
  },

  tuck() {
    try { localStorage.setItem(TUCK_KEY, "1") } catch (_e) { /* not kept */ }
    this.pushEvent("toggle", {open: false})
    this.applyTuck()
  },

  untuck() {
    try { localStorage.removeItem(TUCK_KEY) } catch (_e) { /* not kept */ }
    this.applyTuck()
  },

  // A class on <html>, which LiveView never patches, so it survives renders.
  applyTuck() {
    let tucked = false
    try { tucked = localStorage.getItem(TUCK_KEY) === "1" } catch (_e) { tucked = false }
    document.documentElement.classList.toggle("pa-tucked", tucked)
  },
}

export default AssistantWindow
