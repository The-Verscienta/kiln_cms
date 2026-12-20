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
//
// A reconnect is a rebuild too, but by a new server process, which has only
// the saved record: text the old one had received and not saved yet is gone
// there, and on screen nowhere but here. So after one only an input that shows
// the last saved value takes the new one.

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
  return /^(form|col_child|_kiln_inline)\[/.test(el.name || "") ? el.name : null
}

// Per input:
//   `server`  the last value a patch brought
//   `sent`    the last value on screen that the server is known to have had
//             (it can store it otherwise, trimmed say)
//   `saved`   the last `server` the form had nothing unsaved at
//   `stamp`   the form generation of these
//   `base`    the generation whose value the text on screen was typed over:
//             behind `stamp` once that value changed under unsent typing
const known = new WeakMap()

export const formStamp = form => form?.querySelector(STAMP)?.value
const stampOf = el => formStamp(el.form)
const nonceOf = stamp => stamp?.split("-")[0]
const isSaved = el => el.form?.dataset?.dirty !== "true"

// The value as rendered, in the form `value` gives it back: the browser turns
// a textarea's CRLF into LF and strips line breaks from an input.
function rendered(el) {
  const probe = el.cloneNode(false)
  probe.value = el.defaultValue
  return probe.value
}

function stateOf(el) {
  if (known.has(el)) return known.get(el)
  const server = rendered(el)
  const stamp = stampOf(el)
  return {server, sent: server, saved: server, stamp, base: stamp}
}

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
// Not under typing that is still unsent, when only the window lost focus.
export function noteFocus(el) {
  if (!fieldName(el) || el.dataset?.caretField) return
  const state = stateOf(el)
  const stamp = stampOf(el)
  known.set(el, unsent(el) ? state : {...state, stamp, base: stamp})
}

// After a patch: a form with nothing unsaved makes its values the saved ones.
export function noteSaved(el) {
  const state = known.get(el)
  if (state && isSaved(el)) known.set(el, {...state, saved: state.server})
}

// From LiveSocket's `onBeforeElUpdated`, which also runs for the focused input
// that LiveView is about to leave alone. Only a new generation of the form
// replaces what is on screen: within one, the server's value is this person's
// own, perhaps trimmed under the caret. LiveView puts the caret back itself.
// True when someone else's value replaced the one on screen.
//
// Not for the copy LiveView patches behind a form that waits for a reply
// (`isConnected`): that copy comes through here as `to` once the reply is in.
export function carryFocusedValue(from, to, focused) {
  if (!from.isConnected || !fieldName(from) || from.dataset?.caretField) return false
  const before = stateOf(from)
  const stamp = stampOf(from)
  const server = to.value
  const saved = isSaved(from) ? server : before.saved
  if (from !== focused) {
    known.set(from, {server, sent: server, saved, stamp, base: stamp})
    return false
  }

  const rebuilt = before.stamp !== stamp
  const rejoined = nonceOf(before.stamp) !== nonceOf(stamp)
  // What the text on screen stood on, as far as this server process can know.
  const basis = rejoined ? before.saved : before.server
  const clean = rejoined
    ? from.value === server || (from.value === basis && before.base === before.stamp)
    : !unsent(from)

  if (clean) {
    const replaced = rebuilt && server !== basis && from.value !== server
    if (rebuilt) from.value = server
    known.set(from, {server, sent: from.value, saved, stamp, base: stamp})
    return replaced
  }

  if (rebuilt && from.value === server) {
    // The typing was on its way when the form was rebuilt, so the server
    // dropped it; it is only LiveView's copy of this input that still has it.
    known.set(from, {...before, stamp})
  } else {
    const onTop = before.base === before.stamp && (!rebuilt || server === basis)
    known.set(from, {server, sent: server, saved, stamp, base: onTop ? stamp : before.base})
  }
  return false
}

// Read out, once, that the focused field changed under the person.
export function announceReplaced(form) {
  const region = form?.querySelector("#form-focus-status")
  if (!region) return
  // Emptied first: the same words again would not be a change to read out.
  region.textContent = ""
  setTimeout(() => (region.textContent = region.dataset.updated), 100)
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
    this.onPatch = () => {
      noteSaved(document.activeElement)
      this.report()
    }
    // A date of the person's own that went with the old process's input
    // (assets/js/utc_datetime.js): under a stamp this one doesn't know.
    this.onLost = ({detail: {field, nonce}}) => this.push(field, `${nonce}-`).catch(() => {})
    // After LiveView's own blur handling, which sends the typing first.
    this.onFocusOut = () => setTimeout(() => this.report())
    this.form.addEventListener("focusin", this.onFocusIn)
    this.form.addEventListener("focusout", this.onFocusOut)
    this.form.addEventListener("input", this.onInput)
    // Every patch, for the one that shows the typing arrived and the one that
    // follows a reconnect: that server process knows nothing yet, and the
    // stamp's nonce says it is a new one.
    window.addEventListener("phx:update", this.onPatch)
    window.addEventListener("kiln:unsent-lost", this.onLost)
    noteFocus(document.activeElement)
    this.report()
  },
  destroyed() {
    this.form.removeEventListener("focusin", this.onFocusIn)
    this.form.removeEventListener("focusout", this.onFocusOut)
    this.form.removeEventListener("input", this.onInput)
    window.removeEventListener("phx:update", this.onPatch)
    window.removeEventListener("kiln:unsent-lost", this.onLost)
  },
  report() {
    // Still the input after a switch to another window or tab, which blurs it.
    const el = document.activeElement
    const name = el?.form === this.form ? fieldName(el) : null
    const field = name && unsent(el) ? name : null
    const current = formStamp(this.form)
    const key = JSON.stringify([nonceOf(current), field])
    if (key === this.sent) return
    this.sent = key
    // The stamp the typing is based on, which a reconnect may have left
    // behind. The caret alone in a date is based on what is there now.
    const stamp = field && !el.dataset?.caretField ? stateOf(el).base : current
    this.push(field, stamp).catch(() => {
      // Not connected: say it again once there is a page to say it to.
      if (this.sent === key) this.sent = null
    })
  },
  push(field, stamp) {
    return this.pushEvent("unsent_field", {field, stamp})
  },
}
