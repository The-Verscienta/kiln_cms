// The client half of the content list's person picker (#3937,
// `KilnCMSWeb.EditorLive.PersonFilter`). The server owns the people, the
// search and the pick; this adds what a round trip can't do well:
//
//   * the WAI-ARIA combobox keys on the search input: Down/Up move through
//     the options (`aria-activedescendant`, focus stays in the input), Enter
//     picks the active one, Escape and Tab close. While the list is open
//     Enter never submits the condition; once a person is picked it does;
//   * focus: a click on an option must not take focus from the input, so the
//     next Enter adds the condition;
//   * the input's text after a pick. LiveView leaves a focused input's value
//     alone when it patches, so the server bumps `data-sync` whenever it
//     replaced the text and the hook writes `data-query` in. The option's
//     label is also written at once, before the pick is pushed, so a debounced
//     change still on its way carries the label and not the half-typed query;
//   * validity: text that is not a pick makes the input invalid, so the
//     browser says "Pick a person from the list" instead of sending it.
//
// The hook sits on the picker's root; `pickerKey` and `nextActive` are
// exported for the unit tests.

// What a key does, given whether the list is open and whether an option is
// highlighted: one of "next", "prev", "open", "pick", "block", "close",
// "close-through" (close, and let the key do its own work) or null.
export const pickerKey = (key, {open, active, composing}) => {
  switch (key) {
    case "ArrowDown":
      return open ? "next" : "open"
    case "ArrowUp":
      return open ? "prev" : null
    case "Enter":
      // An Enter that ends an IME composition is not a pick or a submit.
      if (composing) return null
      if (!open) return null
      return active ? "pick" : "block"
    case "Escape":
      return open ? "close" : null
    case "Tab":
      return open ? "close-through" : null
    default:
      return null
  }
}

// The highlighted index after a move of `delta` among `count` options; -1 is
// "none", and Up from there lands on the last.
export const nextActive = (active, delta, count) => {
  if (count === 0) return -1
  if (active === -1 && delta < 0) return count - 1
  return (active + delta + count) % count
}

export const PersonFilter = {
  mounted() {
    this.active = -1
    this.sync = this.el.dataset.sync
    this.onKey = e => this.key(e)
    this.onInput = e => {
      if (!e.target.matches("[data-person-search]")) return
      // New text is a new result set: the highlight starts over.
      this.active = -1
      this.validate()
    }
    // The label goes into the input before LiveView pushes the pick. A click
    // on the input itself reopens a closed list: it may already have focus
    // (after Escape or a pick), and focus alone would not fire again.
    this.onClick = e => {
      const option = e.target.closest("[data-person-option]")
      if (option) this.take(option)
      else if (e.target.closest("[data-person-search]") && !this.isOpen())
        this.pushEvent("person_filter_open", {})
    }
    // Focus stays in the input when an option is clicked.
    this.onMouseDown = e => {
      if (e.target.closest("[data-person-option]")) e.preventDefault()
    }
    this.el.addEventListener("keydown", this.onKey)
    this.el.addEventListener("input", this.onInput)
    this.el.addEventListener("click", this.onClick, true)
    this.el.addEventListener("mousedown", this.onMouseDown)
    this.validate()
  },

  updated() {
    if (this.el.dataset.sync !== this.sync) {
      this.sync = this.el.dataset.sync
      this.active = -1
      const input = this.search()
      if (input) input.value = this.el.dataset.query || ""
    }
    this.highlight()
    this.validate()
  },

  destroyed() {
    this.el.removeEventListener("keydown", this.onKey)
    this.el.removeEventListener("input", this.onInput)
    this.el.removeEventListener("click", this.onClick, true)
    this.el.removeEventListener("mousedown", this.onMouseDown)
  },

  search() {
    return this.el.querySelector("[data-person-search]")
  },

  options() {
    return Array.from(this.el.querySelectorAll("[data-person-option]"))
  },

  isOpen() {
    return this.search()?.getAttribute("aria-expanded") === "true"
  },

  key(e) {
    if (!e.target.closest("[data-person-search]")) return

    const options = this.options()
    const action = pickerKey(e.key, {
      open: this.isOpen(),
      active: Boolean(options[this.active]),
      composing: e.isComposing,
    })

    switch (action) {
      case "next":
      case "prev":
        e.preventDefault()
        this.active = nextActive(this.active, action === "next" ? 1 : -1, options.length)
        this.highlight()
        break
      case "open":
        e.preventDefault()
        this.pushEvent("person_filter_open", {})
        break
      case "pick":
        e.preventDefault()
        options[this.active].click()
        break
      case "block":
        e.preventDefault()
        break
      case "close":
        e.preventDefault()
        e.stopPropagation()
        this.active = -1
        this.pushEvent("person_filter_close", {})
        break
      case "close-through":
        this.active = -1
        this.pushEvent("person_filter_close", {})
        break
    }
  },

  take(option) {
    const input = this.search()
    if (input) input.value = option.dataset.label || ""
    this.active = -1
  },

  // Re-applied after every patch: the server renders every option
  // `aria-selected="false"`, so a patch would otherwise clear the highlight.
  highlight() {
    const input = this.search()
    const options = this.options()
    if (this.active >= options.length) this.active = options.length - 1

    options.forEach((option, i) => option.setAttribute("aria-selected", String(i === this.active)))

    const active = options[this.active]
    if (input && active) {
      input.setAttribute("aria-activedescendant", active.id)
      active.scrollIntoView({block: "nearest"})
    } else if (input) {
      input.removeAttribute("aria-activedescendant")
    }
  },

  // Valid only while the text on screen is the pick the hidden input holds.
  validate() {
    const input = this.search()
    if (!input) return
    const value = this.el.querySelector("input[type=hidden]")?.value || ""
    const picked = value !== "" && input.value === (this.el.dataset.picked || "")
    input.setCustomValidity(picked ? "" : this.el.dataset.invalidMessage || "")
  },
}
