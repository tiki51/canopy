// Flash toasts leave on their own: info after 4s, errors after 8s. Hovering
// pauses the clock so a message can be read; clicking still dismisses at once.
//
// The toasts' height also goes on <html> as --toast-h, so the assistant's
// window at phone width can push its content down under them (app.css),
// with a little more for the gaps around them.
const toastSpace = () => {
  const h = [...document.querySelectorAll('[role="alert"].toast')]
    .reduce((sum, t) => sum + t.offsetHeight, 0)
  document.documentElement.style.setProperty("--toast-h", h ? `${h + 12}px` : "0px")
}

const AutoDismiss = {
  mounted() {
    this.delay = parseInt(this.el.dataset.dismissMs || "4000", 10)
    this.arm()
    this.el.addEventListener("mouseenter", () => this.disarm())
    this.el.addEventListener("mouseleave", () => this.arm())
    // hiding sets display: none, which a ResizeObserver sees as size 0
    this.sizer = new ResizeObserver(toastSpace)
    this.sizer.observe(this.el)
  },
  updated() { this.arm() },
  destroyed() {
    this.disarm()
    this.sizer.disconnect()
    toastSpace()
  },
  arm() {
    this.disarm()
    this.timer = setTimeout(() => this.el.click(), this.delay)
  },
  disarm() {
    if (this.timer) { clearTimeout(this.timer); this.timer = null }
  },
}

export default AutoDismiss
