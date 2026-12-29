// The header's check-in cadence caret (#check-in-cadence, beside Check in)
// and its menu (#check-in-menu, one `popover="auto"` element the server
// renders empty, phx-update="ignore"). The menu is the sidebar's Menu, filled
// on each open from the caret's data attributes: data-intervals (the
// backend's [[value, label]]), data-every (the current value, or "off"),
// data-next ("Next at 10:45.") and data-paused (why ticks skip right now).
//
// Details › Automation's Change/Set button ([data-cadence-trigger]) opens the
// same menu. The caret stays in the DOM when HeaderFit hides the group, so
// its data is always there to read.
//
// Picking a value pushes set_check_in_cadence; the current one just closes.
//
// The caret is aria-disabled rather than disabled when there's no usable
// owner, so picking Off then leaves focus on it instead of dropping it to
// <body>. When Details' Change was the trigger and the reply removes it, focus
// goes to the caret if it shows, else to the Automation row.
import Menu from "../sidebar/menu"

const FOOTER = "Skipped when nothing has changed; stops when the task is done."
const TRIGGERS = "#check-in-cadence, [data-cadence-trigger]"

const disabled = el => el.disabled || el.getAttribute("aria-disabled") === "true"
const shown = el => el.offsetParent !== null

const CheckInCadence = {
  mounted() {
    // aria-expanded belongs to this hook while the menu is open, not to the
    // server's patches (a re-render would put "false" back)
    this.js().ignoreAttributes(this.el, ["aria-expanded"])
    this.menuEl = document.getElementById("check-in-menu")
    this.menu = new Menu(this.menuEl, {
      subId: "check-in-submenu",
      onClose: trigger => {
        if (trigger && trigger.isConnected && trigger.hasAttribute("aria-expanded"))
          trigger.setAttribute("aria-expanded", "false")
      },
    })

    // A click on a trigger while the menu is open has already light-dismissed
    // it on pointerdown; the click then mustn't open it again. Any click
    // spends the flag (a press dragged off the trigger clicks elsewhere), and
    // a keyboard click (detail 0) never had a pointerdown to set it.
    this.onPointerDown = e => {
      this.wasOpen = this.menu.isOpen() && Boolean(e.target.closest(TRIGGERS))
    }
    this.onClick = e => {
      const wasOpen = this.wasOpen && e.detail > 0
      this.wasOpen = false
      const trigger = e.target.closest(TRIGGERS)
      if (!trigger) return
      e.preventDefault()
      if (wasOpen || disabled(trigger)) return
      this.open(trigger)
    }
    this.onKey = e => {
      if (e.key === "ArrowDown" && !disabled(this.el)) {
        e.preventDefault()
        this.open(this.el)
      }
    }
    document.addEventListener("pointerdown", this.onPointerDown, true)
    document.addEventListener("click", this.onClick)
    this.el.addEventListener("keydown", this.onKey)
  },

  destroyed() {
    document.removeEventListener("pointerdown", this.onPointerDown, true)
    document.removeEventListener("click", this.onClick)
    this.menu.destroy()
  },

  open(trigger) {
    const data = this.el.dataset
    const every = data.every || "off"
    const intervals = JSON.parse(data.intervals || "[]")
    const footer = data.paused ? `${data.paused}. ${FOOTER}` : data.next ? `${data.next} ${FOOTER}` : FOOTER

    const items = [
      {note: "Check in automatically", heading: true},
      ...intervals.map(([value, label]) => ({
        label,
        checked: value === every,
        run: () => {
          // focus goes back before the menu hides, so the popover's own
          // focus restore has nothing to do
          trigger.focus()
          if (value !== every) {
            this.picked = trigger
            this.pushEvent("set_check_in_cadence", {every: value})
          }
        },
      })),
      {separator: true},
      {note: footer},
    ]

    this.menu.open({items, label: "Check in automatically", trigger, back: trigger, focus: "checked"})
    if (trigger !== this.el) this.js().ignoreAttributes(trigger, ["aria-expanded"])
    trigger.setAttribute("aria-expanded", "true")
    this.place(trigger)
  },

  // The reply to a pick has been patched in: if it took away the trigger
  // that had focus (Details' Change goes when the owner is unusable), focus
  // the caret, or the Automation row when HeaderFit has hidden the caret.
  updated() {
    const trigger = this.picked
    this.picked = null
    if (!trigger || (trigger.isConnected && !disabled(trigger))) return
    const active = document.activeElement
    if (active && active !== document.body && active.isConnected) return
    const target = shown(this.el) ? this.el : document.getElementById("details-check-in-cadence")
    if (target) target.focus()
  },

  // Below the trigger, right edges aligned, flipping above when there's no
  // room, and kept inside the viewport.
  place(trigger) {
    const rect = trigger.getBoundingClientRect()
    const el = this.menuEl
    const w = el.offsetWidth, h = el.offsetHeight
    const vw = window.innerWidth, vh = window.innerHeight
    const left = Math.max(4, Math.min(rect.right - w, vw - w - 4))
    let top = rect.bottom + 4
    if (top + h > vh - 4) top = Math.max(4, rect.top - h - 4)
    el.style.left = `${left}px`
    el.style.top = `${top}px`
  },
}

export default CheckInCadence
