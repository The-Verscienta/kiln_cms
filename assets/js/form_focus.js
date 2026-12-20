// The content editor's focused input across a server-side rebuild (#3877).
//
// When another editor saves, an idle editor's form is rebuilt from the record.
// LiveView patches every input except the one that has focus, so that one went
// on showing the old value, and the next keystroke posted it back over the
// other person's. An input with nothing unsent in it can simply take the new
// value (`carryFocusedValue`). One that holds typing the server hasn't had
// keeps it, and the server is told which field that is (`FormFocus`), so a
// save that changes that very field stops with the conflict banner instead.
//
// What tells the two apart is kept per element here rather than read off
// `defaultValue`: LiveView leaves a focused textarea's text content alone, so
// its default goes stale after the first patch.

const STAMP = "[name=_form_version]"

// The inputs that keep what the browser shows while focused. LiveView does
// patch a focused checkbox or radio, and a select whose options changed.
const PATCHED = ["hidden", "checkbox", "radio", "file", "button", "submit", "reset", "image"]

// The name the server knows the input's value by, or null for one that holds
// nothing of the record (a search or "add" box). A date's visible input has no
// name of its own and says whose value it edits in `data-caret-field`.
export function fieldName(el) {
  if (!el || !["INPUT", "TEXTAREA"].includes(el.tagName) || PATCHED.includes(el.type)) return null
  if (el.dataset?.caretField) return el.dataset.caretField
  return /^(form|col_child)\[/.test(el.name || "") ? el.name : null
}

// Per input: `server`, the last value a patch brought; `sent`, the last value
// on screen that the server is known to have had (it can store it otherwise,
// trimmed say); and `stamp`, the form generation both belong to.
const known = new WeakMap()

const stampOf = el => el.form?.querySelector(STAMP)?.value

const stateOf = el =>
  known.get(el) || {server: el.defaultValue, sent: el.defaultValue, stamp: stampOf(el)}

// Whether the input holds something the server hasn't had. Half a number or
// half a date reads as an empty value, so `badInput` counts too.
export function unsent(el) {
  // LiveView never patches a date's visible input (`phx-update="ignore"`), so
  // there is no server value to compare with: the caret alone counts.
  if (el.dataset?.caretField || el.validity?.badInput) return true
  const {server, sent} = stateOf(el)
  return el.value !== server && el.value !== sent
}

// Remember what an input shows, and since which generation, as it takes focus:
// patches that left it alone may have moved the form on since the last note.
export function noteFocus(el) {
  if (fieldName(el)) known.set(el, {...stateOf(el), stamp: stampOf(el)})
}

// From LiveSocket's `onBeforeElUpdated`, which also runs for the focused input
// that LiveView is about to leave alone. Only a new generation of the form
// replaces what is on screen: within one, the server's value is this person's
// own, perhaps trimmed under the caret. LiveView puts the caret back itself.
//
// Not for the copy LiveView patches behind a form that waits for a reply
// (`isConnected`): that copy comes through here as `to` once the reply is in.
export function carryFocusedValue(from, to, focused) {
  if (!from.isConnected || !fieldName(from) || from.dataset?.caretField) return
  const stamp = stampOf(from)
  const server = to.value
  if (from !== focused) return void known.set(from, {server, sent: server, stamp})

  const before = stateOf(from)
  const rebuilt = before.stamp !== stamp
  if (!unsent(from)) {
    if (rebuilt) from.value = server
    known.set(from, {server, sent: from.value, stamp})
  } else if (rebuilt && from.value === server) {
    // The typing was on its way when the form was rebuilt, so the server
    // dropped it; it is only LiveView's copy of this input that still has it.
    known.set(from, {...before, stamp})
  } else {
    known.set(from, {server, sent: server, stamp})
  }
}

// Tells the server which field holds unsent typing, or that none does. Not a
// field lock: `field_focus` / `field_blur` hold those. On an element of its
// own beside the stamp, since LiveView holds back patches to a hook's element
// until the server has answered its push.
export const FormFocus = {
  mounted() {
    this.form = this.el.closest("form")
    this.onFocusIn = e => {
      noteFocus(e.target)
      this.report()
    }
    this.onInput = () => this.report()
    // After LiveView's own blur handling, which sends the typing first.
    this.onFocusOut = () => setTimeout(() => this.report())
    this.form.addEventListener("focusin", this.onFocusIn)
    this.form.addEventListener("focusout", this.onFocusOut)
    this.form.addEventListener("input", this.onInput)
    // Every patch, for the one that shows the typing arrived and the one that
    // follows a reconnect: that server process knows nothing yet, and the
    // stamp's nonce says it is a new one.
    window.addEventListener("phx:update", this.onInput)
    noteFocus(document.activeElement)
    this.report()
  },
  destroyed() {
    this.form.removeEventListener("focusin", this.onFocusIn)
    this.form.removeEventListener("focusout", this.onFocusOut)
    this.form.removeEventListener("input", this.onInput)
    window.removeEventListener("phx:update", this.onInput)
  },
  report() {
    // Still the input after a switch to another window or tab, which blurs it.
    const el = document.activeElement
    const name = el?.form === this.form ? fieldName(el) : null
    const field = name && unsent(el) ? name : null
    const stamp = this.form.querySelector(STAMP)?.value
    const key = JSON.stringify([stamp?.split("-")[0], field])
    if (key === this.sent) return
    this.sent = key
    this.pushEvent("unsent_field", {field, stamp}).catch(() => {
      // Not connected: say it again once there is a page to say it to.
      if (this.sent === key) this.sent = null
    })
  },
}
