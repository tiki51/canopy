// The sidebar's project blocks (CanopyWeb.Sidebar), on #sidebar-projects:
//
//   * the row and section menu (../sidebar/menu.js): the ⋯ buttons,
//     right-click (fine pointers only: iOS never fires it, and on Android it
//     would replace the link menu), or Shift+F10 / the ContextMenu key on a
//     row link or a section header
//   * naming a section in place: the project's + and *New section…* open the
//     editor under the project row, *Rename section* the one in its header.
//     Enter saves, Esc or leaving the field cancels; a refused name stays
//     open with the reason under it
//   * a section's icon: the editor's slot (and *Set icon…*) opens the emoji
//     picker (../sidebar/emoji_picker.js). On an existing section a pick or
//     Remove saves at once (`rename_section` with the icon alone); on a new
//     one it fills the slot, sent with the name
//   * dragging rows onto sections and sections into order (../sidebar/drag.js)
//
// Every change is a Nav event (CanopyWeb.Nav) with a reply; the server's
// render puts things where they belong. Show/hide and attributes on
// server-rendered elements go through the sticky `this.js()`, because the
// sidebar re-renders on every new message anywhere.
import copyText from "../copy_text"
import Menu from "../sidebar/menu"
import SidebarDrag from "../sidebar/drag"
import {markKeyboardArchive} from "../sidebar/archive_origin"
import EmojiPicker from "../sidebar/emoji_picker"

const ROW = "li[data-channel-id]"
const SECTION = "ul[data-section-id]"

const SidebarChannels = {
  mounted() {
    this.menu = new Menu(document.getElementById("sidebar-menu"), {
      onClose: trigger => {
        this.expanded.disconnect()
        if (trigger && trigger.isConnected) this.js().setAttribute(trigger, "aria-expanded", "false")
      },
    })
    // A re-render of the row (a message anywhere) puts the ⋯ button's
    // server-rendered aria-expanded="false" back while its menu is open.
    this.expanded = new MutationObserver(records => {
      for (const {target} of records) {
        if (target.getAttribute("aria-expanded") !== "true") target.setAttribute("aria-expanded", "true")
      }
    })
    this.picker = new EmojiPicker(document.getElementById("sidebar-emoji-picker"), {
      onPick: icon => this.pickIcon(icon),
      onDismiss: reason => this.pickerDismissed(reason),
    })
    this.fine = window.matchMedia("(pointer: fine)")
    this.editing = null
    this.handlers = {
      pointerdown: e => this.pointerDown(e),
      click: e => this.click(e),
      contextmenu: e => this.contextMenu(e),
      keydown: e => this.key(e),
      submit: e => this.submit(e),
      focusout: e => this.focusOut(e),
    }
    for (const [type, fn] of Object.entries(this.handlers)) this.el.addEventListener(type, fn)
    this.drag = new SidebarDrag(this)
  },

  updated() { this.drag.refresh() },

  destroyed() {
    for (const [type, fn] of Object.entries(this.handlers)) this.el.removeEventListener(type, fn)
    this.expanded.disconnect()
    clearTimeout(this.copyTimer)
    this.menu.destroy()
    this.picker.destroy()
    this.drag.destroy()
  },

  closeMenu() { this.menu.hide({focus: false}) },

  // -- Opening menus ---------------------------------------------------------

  click(e) {
    const slot = e.target.closest("[data-icon-slot]")
    if (slot) {
      this.slotClick(slot)
      return
    }
    const add = e.target.closest("[data-new-section]")
    if (add) {
      this.openEditor(this.createEditor(add.dataset.newSection), "", add)
      return
    }
    const more = e.target.closest("[data-menu]")
    if (more) {
      e.preventDefault()
      this.openMenu(more, {trigger: more, anchor: more})
    }
  },

  contextMenu(e) {
    if (!this.fine.matches || e.target.closest("[data-section-editor]")) return
    const target = e.target.closest(`${ROW}, [data-section-header]`)
    if (!target) return
    e.preventDefault()
    const at = {x: e.clientX, y: e.clientY}
    // macOS fires contextmenu on mousedown: opened now, the popover's light
    // dismiss would close it on the pointerup that follows. Wait for it.
    if (e.buttons === 0) { this.openMenu(target, {at}); return }
    window.addEventListener("pointerup", () => setTimeout(() => {
      if (target.isConnected) this.openMenu(target, {at})
    }), {once: true, capture: true})
  },

  key(e) {
    if (e.key === "Escape" && this.editing && this.editing.wrapper.contains(e.target)) {
      e.preventDefault()
      this.closeEditor(true)
      return
    }
    if (!(e.key === "ContextMenu" || (e.shiftKey && e.key === "F10"))) return
    const on = e.target.closest('a[id^="sidebar-channel-"], [data-section-handle]')
    if (!on) return
    e.preventDefault()
    this.openMenu(on, {anchor: on.closest(`${ROW}, [data-section-header]`)})
  },

  // `from` is anything inside a row or a section header.
  openMenu(from, {trigger, anchor, at}) {
    const row = from.closest(ROW)
    const header = from.closest("[data-section-header]")
    let spec
    if (row) spec = this.channelMenu(row)
    else if (header) spec = this.sectionMenu(header.closest(SECTION))
    else return
    const button = trigger || (row || header).querySelector("[data-menu]")
    // a Copy link still counting down belongs to the menu being replaced
    clearTimeout(this.copyTimer)
    this.menu.open({...spec, anchor, at, trigger: button})
    if (button) {
      this.js().setAttribute(button, "aria-expanded", "true")
      this.expanded.observe(button, {attributes: true, attributeFilter: ["aria-expanded"]})
    }
  },

  channelMenu(row) {
    const id = row.dataset.channelId
    const current = row.dataset.sectionId || ""
    const project = row.closest("[data-repo-id]")
    const link = this.rowLink(id)
    const sections = [...project.querySelectorAll(SECTION)].map(s => ({id: s.dataset.sectionId, label: sectionLabel(s)}))
    const move = [
      ...sections.map(s => ({label: s.label, checked: s.id === current, run: () => this.moveChannel(row, s.id)})),
      ...(sections.length ? [{separator: true}] : []),
      {
        label: "New section…",
        icon: "hero-plus-mini",
        run: () => this.openEditor(this.createEditor(project.dataset.repoId), "", link, {moveChannel: id}),
      },
      {label: "Remove from section", icon: "hero-arrow-uturn-up-mini", disabled: !current, run: () => this.moveChannel(row, "")},
    ]
    const items = [
      {label: "Move to section", icon: "hero-folder-arrow-down-mini", submenu: move},
      {
        label: "Mark as read",
        icon: "hero-envelope-open-mini",
        disabled: row.dataset.unread !== "true",
        run: () => this.pushEvent("mark_channel_read", {id}, () => this.focusRow(id)),
      },
      {
        label: "Copy link",
        icon: "hero-link-mini",
        run: (_kb, el) => {
          copyText(new URL(`/channels/${id}`, window.location.origin).href)
          el.querySelector(".truncate").textContent = "Copied"
          this.copyTimer = setTimeout(() => this.menu.hide(), 600)
          return "keep"
        },
      },
    ]
    if (row.dataset.archived !== "true") {
      items.push({separator: true}, {
        label: "Archive channel",
        icon: "hero-archive-box-arrow-down-mini",
        run: kb => this.archive(row, kb),
      })
    }
    return {items, label: `#${row.dataset.name}`, back: link}
  },

  sectionMenu(section) {
    const id = section.dataset.sectionId
    const all = [...section.parentElement.querySelectorAll(`:scope > ${SECTION}`)]
    const at = all.indexOf(section)
    const toggle = this.sectionToggle(id)
    const move = index => this.pushEvent("move_section", {id, index}, () => this.focusSection(id))
    const editor = () => document.getElementById(`sidebar-rename-section-${id}`)
    const name = section.dataset.sectionName
    return {
      label: `Section ${name}`,
      back: toggle,
      items: [
        {label: "Rename section", run: () => this.openEditor(editor(), name, toggle)},
        {
          label: section.dataset.sectionIcon ? "Change icon…" : "Set icon…",
          run: () => this.openEditor(editor(), name, toggle, {picker: true, fromSetIcon: true}),
        },
        {label: "Move up", disabled: at <= 0, run: () => move(at - 1)},
        {label: "Move down", disabled: at === all.length - 1, run: () => move(at + 1)},
        {separator: true},
        {label: "Delete section", danger: true, run: () => this.deleteSection(section)},
        {note: "Its channels move back to the top of the project. Nothing is archived."},
      ],
    }
  },

  // -- Actions ---------------------------------------------------------------

  moveChannel(row, sectionId) {
    const id = row.dataset.channelId
    if ((row.dataset.sectionId || "") === sectionId) { this.focusRow(id); return }
    this.pushEvent("move_channel", {id, section_id: sectionId}, () => this.focusRow(id))
  },

  archive(row, viaKeyboard) {
    const id = row.dataset.channelId
    const fallback = this.neighbour(row)
    if (viaKeyboard) markKeyboardArchive()
    this.pushEvent("archive_channel", {id}, reply => {
      // from the keyboard the Undo toast takes focus; otherwise stay on the
      // row, or its neighbour once it folded into "N archived"
      if (!viaKeyboard && reply && reply.ok) this.focusRow(id, fallback)
    })
  },

  deleteSection(section) {
    const project = section.closest("[data-repo-id]")
    const first = section.querySelector(`${ROW} a`)
    this.pushEvent("delete_section", {id: section.dataset.sectionId}, () => {
      requestAnimationFrame(() => {
        const target = (first && first.isConnected && first) || project.querySelector(`${ROW} a`) || project.querySelector("[data-new-section]")
        if (target) target.focus()
      })
    })
  },

  // -- Naming in place -------------------------------------------------------

  createEditor(repoId) { return document.getElementById(`sidebar-new-section-${repoId}`) },

  openEditor(wrapper, value, returnTo, extra = {}) {
    if (!wrapper) return
    if (this.editing) this.closeEditor(false)
    const input = wrapper.querySelector("input")
    const error = wrapper.querySelector('[role="alert"]')
    const slot = wrapper.querySelector("[data-icon-slot]")
    const section = wrapper.dataset.sectionEditor === "rename" ? wrapper.closest(SECTION) : null
    // not js().show/hide: those test visibility now and act a frame later,
    // so a hide and a show in one frame (+ twice) cancel out. Class ops
    // queue in order, and the last one wins.
    this.js().removeClass(wrapper, "hidden")
    input.value = value
    error.textContent = ""
    const editing = {
      wrapper, input, error, slot, returnTo,
      busy: false,
      icon: (section && section.dataset.sectionIcon) || "",
      original: value,
      slotDownWhileOpen: false,
      ...extra,
    }
    this.editing = editing
    this.paintSlot(editing)
    requestAnimationFrame(() => {
      if (this.editing !== editing) return
      input.focus()
      input.select()
      if (extra.picker) this.openPicker(editing)
    })
  },

  closeEditor(focusBack) {
    const editing = this.editing
    if (!editing) return
    this.editing = null
    this.picker.hide("self")
    this.js().addClass(editing.wrapper, "hidden")
    editing.input.value = ""
    editing.error.textContent = ""
    editing.icon = ""
    this.paintSlot(editing)
    if (focusBack && editing.returnTo && editing.returnTo.isConnected) editing.returnTo.focus()
  },

  // Focus going into the picker isn't leaving: the picker's own close
  // decides then (pickerDismissed).
  focusOut(e) {
    const editing = this.editing
    if (!editing || editing.busy || !editing.wrapper.contains(e.target)) return
    const to = e.relatedTarget
    if (to && (editing.wrapper.contains(to) || this.picker.contains(to))) return
    if (this.picker.isOpen()) return
    this.closeEditor(false)
  },

  submit(e) {
    const wrapper = e.target.closest("[data-section-editor]")
    if (!wrapper) return
    e.preventDefault()
    const editing = this.editing
    if (!editing || editing.wrapper !== wrapper || editing.busy) return
    const name = editing.input.value.trim()
    if (name === "") { this.closeEditor(true); return }

    // a rename never sends the icon: picks on a section are saved already
    const create = wrapper.dataset.sectionEditor === "create"
    const [event, params] = create
      ? ["create_section", {repository_id: wrapper.dataset.repoId, name, ...(editing.icon ? {icon: editing.icon} : {})}]
      : ["rename_section", {id: wrapper.dataset.sectionId, name}]
    editing.busy = true
    this.pushEvent(event, params, reply => {
      editing.busy = false
      if (!reply || !reply.ok) {
        if (this.editing !== editing) return
        editing.error.textContent = (reply && reply.error) || "That name could not be saved."
        if (reply && reply.field === "icon") editing.slot.focus()
        else editing.input.focus()
        return
      }
      const id = create ? reply.id : wrapper.dataset.sectionId
      if (this.editing === editing) this.closeEditor(false)
      if (create && editing.moveChannel) {
        const channel = editing.moveChannel
        this.pushEvent("move_channel", {id: channel, section_id: id}, () => this.focusRow(channel))
      } else {
        this.focusSection(id)
      }
    })
  },

  // -- The icon slot and the picker -------------------------------------------

  paintSlot({slot, icon}) {
    if (!slot) return
    slot.querySelector("[data-icon-glyph]").textContent = icon
    slot.querySelector("[data-icon-glyph]").classList.toggle("hidden", !icon)
    slot.querySelector("[data-icon-empty]").classList.toggle("hidden", !!icon)
    slot.toggleAttribute("data-filled", !!icon)
    slot.setAttribute("aria-label", icon ? `Section icon: ${icon}, change` : "Add section icon")
  },

  openPicker(editing) {
    if (this.editing !== editing || !editing.slot) return
    this.picker.open({anchor: editing.slot, current: editing.icon})
  },

  // Pressing the slot while the picker is open light-dismisses it before the
  // click lands; that click must not open it again.
  pointerDown(e) {
    const editing = this.editing
    if (editing && editing.slot && editing.slot.contains(e.target)) {
      editing.slotDownWhileOpen = this.picker.isOpen()
    }
  },

  slotClick(slot) {
    const editing = this.editing
    if (!editing || editing.slot !== slot) return
    const wasOpen = editing.slotDownWhileOpen
    editing.slotDownWhileOpen = false
    if (this.picker.isOpen()) {
      // the browser kept it open (the slot is its `source`): a toggle
      slot.focus()
      this.picker.hide("slot")
      return
    }
    if (!wasOpen) this.openPicker(editing)
  },

  // Esc keeps the editor. A press elsewhere keeps it only when it landed in
  // the editor (Safari doesn't focus a pressed button, hence lastDown), once
  // that press has moved focus.
  pickerDismissed(reason) {
    const editing = this.editing
    if (!editing) return
    if (reason === "esc") { editing.input.focus(); return }
    requestAnimationFrame(() => {
      if (this.editing !== editing) return
      if (editing.wrapper.contains(document.activeElement)) return
      if (editing.wrapper.contains(this.picker.lastDown)) { editing.input.focus(); return }
      this.closeEditor(false)
    })
  },

  // A new section: the slot only. An existing one: saved now, with the icon
  // alone (Nav keeps the name it has), so a half-typed name is neither sent
  // nor lost. Focus moves before the picker closes, so its own focus
  // restore stays out of the way.
  pickIcon(icon) {
    const editing = this.editing
    if (!editing) return Promise.resolve({ok: true})
    if (editing.wrapper.dataset.sectionEditor === "create") {
      editing.icon = icon
      this.paintSlot(editing)
      editing.input.focus()
      return Promise.resolve({ok: true})
    }
    // `busy` stays the name's: Enter still saves it while an icon save is in
    // flight, and the picker's own busy flag holds back a second pick.
    const id = editing.wrapper.dataset.sectionId
    return new Promise(resolve => {
      this.pushEvent("rename_section", {id, icon}, reply => {
        // the editor may have closed, or the picker been dismissed, meanwhile
        const live = this.editing === editing
        const shown = live && this.picker.isOpen()
        if (!reply || !reply.ok) {
          const error = (reply && reply.error) || "That icon could not be saved."
          if (live && !shown) editing.error.textContent = error
          resolve({ok: false, error})
          return
        }
        if (live) {
          editing.icon = icon
          this.paintSlot(editing)
        }
        if (shown) {
          if (editing.fromSetIcon && editing.input.value === editing.original) {
            this.sectionToggle(id)?.focus()
            this.closeEditor(false)
            this.flashSection(id)
          } else {
            editing.input.focus()
          }
        }
        resolve({ok: true})
      })
    })
  },

  flashSection(id) {
    requestAnimationFrame(() => {
      const header = document.querySelector(`#sidebar-section-${id} > [data-section-header]`)
      if (header) this.js().transition(header, "section-flash", {time: 1200})
    })
  },

  // -- Focus -----------------------------------------------------------------

  rowLink(id) { return document.getElementById(`sidebar-channel-${id}`) },
  sectionToggle(id) { return document.getElementById(`sidebar-section-toggle-${id}`) },

  // The next visible row, else the previous one: where focus goes when this
  // row leaves the list.
  neighbour(row) {
    const rows = [...this.el.querySelectorAll(ROW)].filter(r => r.offsetParent !== null)
    const at = rows.indexOf(row)
    const other = rows[at + 1] || rows[at - 1]
    return other && other.dataset.channelId
  },

  // After the reply's render: the row, or its collapsed section's header,
  // or the fallback row.
  focusRow(id, fallback) {
    requestAnimationFrame(() => {
      const link = this.rowLink(id)
      if (link && link.offsetParent !== null && link.closest(ROW)) { link.focus(); return }
      const section = link && link.closest(SECTION)
      if (section && link.closest(ROW)) { this.sectionToggle(section.dataset.sectionId)?.focus(); return }
      const other = fallback && this.rowLink(fallback)
      if (other) other.focus()
    })
  },

  focusSection(id) {
    requestAnimationFrame(() => { this.sectionToggle(id)?.focus() })
  },
}

// A section as the menus name it: its icon, then its name.
function sectionLabel(section) {
  const {sectionIcon: icon, sectionName: name} = section.dataset
  return icon ? `${icon} ${name}` : name
}

export default SidebarChannels
