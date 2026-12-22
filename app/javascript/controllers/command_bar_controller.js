import { Controller } from "@hotwired/stimulus"
import { Turbo } from "@hotwired/turbo-rails"

// The ⌘K command bar (shared/_command_bar), the standard of the Patchwork design guide. The commands
// are in the page, one .cmdk-item each, and typing filters them. The search command opens the
// archive list with the typed text, so the bar asks the server for nothing.
export default class extends Controller {
  static targets = ["dialog", "input", "list", "search", "empty", "recent"]

  keydown(event) {
    // Ctrl+K deletes to the end of the line on a Mac, so only ⌘K opens the bar there.
    const modifier = /mac|iphone|ipad/i.test(navigator.platform) ? event.metaKey : event.ctrlKey
    if (!modifier || event.shiftKey || event.altKey || event.key.toLowerCase() !== "k") return
    event.preventDefault()
    this.dialogTarget.open ? this.dialogTarget.close() : this.open()
  }

  trigger(event) {
    if (event.target.closest("[data-command-bar-trigger]")) this.open()
  }

  open() {
    if (this.dialogTarget.open) return
    this.inputTarget.value = ""
    this.dialogTarget.showModal()
    this.filter()
    this.inputTarget.focus()
  }

  // A new page takes the dialog out of the top layer but keeps it open, so it is no longer modal.
  // The page refresh of a running archive (a morph) does not touch it.
  leave(event) {
    if (event.detail.renderMethod !== "morph" && this.dialogTarget.open) this.dialogTarget.close()
  }

  // A click on the backdrop has the dialog itself as its target.
  backdrop(event) {
    if (event.target === this.dialogTarget) this.dialogTarget.close()
  }

  // Escape closes a <dialog> without help. An Enter that ends an input method composition is not a choice.
  navigate(event) {
    if (event.isComposing) return
    const items = this.visibleItems()
    const index = items.findIndex((item) => item.getAttribute("aria-selected") === "true")
    if (event.key === "ArrowDown") this.select(items[Math.min(index + 1, items.length - 1)], true)
    else if (event.key === "ArrowUp") this.select(items[Math.max(index - 1, 0)], true)
    else if (event.key === "Enter") { if (items[index]) this.run(items[index]) }
    else return
    event.preventDefault()
  }

  hover(event) {
    this.select(event.currentTarget)
  }

  choose(event) {
    this.run(event.currentTarget)
  }

  filter() {
    const query = this.inputTarget.value.trim()
    const terms = query.toLowerCase().split(/\s+/).filter(Boolean)
    this.renderRecent(query === "")
    this.listTarget.querySelectorAll(".cmdk-item").forEach((item) => {
      const text = `${item.textContent} ${item.dataset.keywords || ""}`.toLowerCase()
      item.hidden = !terms.every((term) => text.includes(term))
    })
    if (this.hasSearchTarget) {
      this.searchTarget.hidden = query === ""
      this.searchTarget.querySelector("[data-query]").textContent = `“${query}”`
    }
    this.listTarget.querySelectorAll(".cmdk-section").forEach((section) => {
      section.hidden = !section.querySelector(".cmdk-item:not([hidden])")
    })
    const items = this.visibleItems()
    this.emptyTarget.hidden = items.length > 0
    // "log" and "out" find Sign out too. Enter signs out only for the full words.
    const signOut = /^(sign|log) ?out$/i.test(query)
    this.select(items.find((item) => query === "" || signOut || item.dataset.command !== "signout"), true)
  }

  visibleItems() {
    return [...this.listTarget.querySelectorAll(".cmdk-item")].filter((item) => !item.closest("[hidden]"))
  }

  // The input keeps the focus. aria-activedescendant tells a screen reader which item is selected.
  select(selected, scroll = false) {
    this.listTarget.querySelectorAll(".cmdk-item").forEach((item) => item.setAttribute("aria-selected", String(item === selected)))
    if (!selected) return this.inputTarget.removeAttribute("aria-activedescendant")
    selected.id ||= `command_bar_option_${this.nextId = (this.nextId || 0) + 1}`
    this.inputTarget.setAttribute("aria-activedescendant", selected.id)
    if (scroll) selected.scrollIntoView({ block: "nearest" })
  }

  run(item) {
    const { href, command } = item.dataset
    const query = this.inputTarget.value.trim()
    this.dialogTarget.close()
    if (command === "theme") document.querySelector("[data-theme-toggle]")?.click()
    else if (command === "signout") document.querySelector("#account form")?.requestSubmit()
    else if (command === "search") Turbo.visit(`${href}?${new URLSearchParams({ q: query })}`)
    else {
      this.remember(href)
      Turbo.visit(href)
    }
  }

  // The last 5 pages picked, in this browser only. A page that this person cannot open is not in the
  // list, so it does not show either.
  renderRecent(show) {
    const items = show ? this.recent().map((href) => this.listTarget.querySelector(`.cmdk-item[data-page][data-href="${CSS.escape(href)}"]`)).filter(Boolean) : []
    this.recentTarget.querySelectorAll(".cmdk-item").forEach((item) => item.remove())
    this.recentTarget.append(...items.map((item) => {
      const copy = item.cloneNode(true)
      copy.removeAttribute("id")
      copy.removeAttribute("data-page")
      return copy
    }))
  }

  recent() {
    try {
      const hrefs = JSON.parse(localStorage.getItem("stash:command-bar:recent"))
      return Array.isArray(hrefs) ? hrefs.map(String) : []
    } catch { return [] }
  }

  remember(href) {
    const hrefs = [href, ...this.recent().filter((other) => other !== href)].slice(0, 5)
    try { localStorage.setItem("stash:command-bar:recent", JSON.stringify(hrefs)) } catch { /* private window */ }
  }
}
