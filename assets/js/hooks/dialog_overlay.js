const FOCUSABLE_SELECTOR =
  'a[href], button:not([disabled]), textarea:not([disabled]), input:not([disabled]), select:not([disabled]), [tabindex]:not([tabindex="-1"])'

function focusableElements(root) {
  return [...root.querySelectorAll(FOCUSABLE_SELECTOR)].filter((el) => {
    return el.getAttribute("aria-hidden") !== "true" && !el.closest("[hidden]")
  })
}

const DialogOverlay = {
  mounted() {
    this._panel = this.el.querySelector("[data-drawer-panel]")
    this._onKeyDown = (event) => this._handleKeyDown(event)
    this._onOpen = () => this._activate()
    this._onClose = () => this._deactivate()
    this.el.addEventListener("keydown", this._onKeyDown)
    this.el.addEventListener("zaq:dialog-open", this._onOpen)
    this.el.addEventListener("zaq:dialog-close", this._onClose)
    if (!this.el.hidden) this._activate()
  },

  updated() {
    if (this.el.hidden) this._deactivate()
    else this._activate()
  },

  destroyed() {
    this._deactivate()
    this.el.removeEventListener("keydown", this._onKeyDown)
    this.el.removeEventListener("zaq:dialog-open", this._onOpen)
    this.el.removeEventListener("zaq:dialog-close", this._onClose)
  },

  _activate() {
    if (this._active || this.el.hidden) return
    this._active = true
    this._previouslyFocused = document.activeElement
    this._previousBodyOverflow = document.body.style.overflow
    document.body.style.overflow = "hidden"
    requestAnimationFrame(() => { if (this._active) this._focusInitial() })
  },

  _deactivate() {
    if (!this._active) return
    this._active = false
    document.body.style.overflow = this._previousBodyOverflow || ""
    const returnFocusId = this.el.dataset.returnFocusId
    const returnTarget = returnFocusId
      ? document.getElementById(returnFocusId)
      : this._previouslyFocused
    returnTarget?.focus?.()
  },

  _focusInitial() {
    const root = this._panel || this.el
    const focusables = focusableElements(root)
    if (focusables.length > 0) {
      focusables[0].focus()
    } else if (root && typeof root.focus === "function") {
      root.focus()
    }
  },

  _handleKeyDown(event) {
    if (!this._active || event.key !== "Tab") return

    const root = this._panel || this.el
    const focusables = focusableElements(root)

    if (focusables.length === 0) {
      event.preventDefault()
      return
    }

    const first = focusables[0]
    const last = focusables[focusables.length - 1]
    const active = document.activeElement

    if (event.shiftKey && active === first) {
      event.preventDefault()
      last.focus()
    } else if (!event.shiftKey && active === last) {
      event.preventDefault()
      first.focus()
    }
  }
}

export default DialogOverlay
