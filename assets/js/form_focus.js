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
//             behind `stamp` once that value changed under unsent typing, until
//             the input takes the server's value or the form is saved. The
//             server having the typing is not enough: it holds it unsaved, and
//             the next process would know nothing of the conflict.
const known = new WeakMap()

// The inputs whose typing the last reconnect kept, with it, and, when that
// typing stands over a value that has changed since, the generation it was
// based on (`takeKept`).
let kept = []

// The inputs that lost focus since the last reconnect. The page may have told
// the new process that the browser keeps the text there, and LiveView patches
// an input that is no longer focused (#3972).
const left = new Set()

// The input LiveView leaves alone in the patch being applied: the one focused
// as it starts. A patch that moves the form, as one that puts the banner above
// it does, takes the focus away until the end.
let focused = null

// The same input, only while the patch is applied. It loses its focus and gets
// it back then with nobody there, which is no reason to give up its field lock
// or to take it (`FormFocus`). A patch that finds nothing to update ends
// without a `phx:update`, hence `notePatchEnd`.
let patching = null
export const notePatchStart = () => {
  focused = patching = document.activeElement
  behind = false
}
export const notePatchEnd = () => {
  patching = null
}

// Whether an input the patch went over holds text typed over a value that has
// changed since, and the dates that do (assets/js/utc_datetime.js).
let behind = false
const heldDates = new Set()

// At once: a hook's `updated` runs after the `phx:update` of its patch.
export function noteHeldDate(hook, held) {
  if (!held) return heldDates.delete(hook)
  heldDates.add(hook)
  withholdContent(hook.form)
}

export const formStamp = form => form?.querySelector(STAMP)?.value
const stampOf = el => formStamp(el.form)

// A stamp is `<process>-<generation>-<saved content it was built from>`, the
// last part empty in a conflict.
const nonceOf = stamp => stamp?.split("-")[0]
export const generationOf = stamp => stamp?.split("-", 2).join("-")
const savedOf = stamp => stamp?.split("-")[2]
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

function note(el, state) {
  known.set(el, state)
  if (generationOf(state.base) !== generationOf(state.stamp)) behind = true
}

// The generation to count an input without unsent typing as based on. Not for
// a patch that follows a reconnect, after which every form looks saved.
const settled = (el, {base, stamp}) => (base === stamp || isSaved(el) ? stampOf(el) : base)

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
  known.set(el, unsent(el) ? state : {...state, stamp: stampOf(el), base: settled(el, state)})
}

// After a patch: a form with nothing unsaved makes its values the saved ones.
export function noteSaved(el) {
  const state = known.get(el)
  if (!state || !isSaved(el)) return
  const stamp = stampOf(el)
  known.set(el, {...state, saved: state.server, ...(unsent(el) ? {} : {stamp, base: stamp})})
}

// From LiveSocket's `onBeforeElUpdated`, which also runs for the focused input
// that LiveView is about to leave alone. Only a new generation of the form
// replaces what is on screen: within one, the server's value is this person's
// own, perhaps trimmed under the caret. LiveView puts the caret back itself.
// True when someone else's value replaced the one on screen.
//
// Not for the copy LiveView patches behind a form that waits for a reply
// (`isConnected`): that copy comes through here as `to` once the reply is in.
export function carryFocusedValue(from, to) {
  if (!from.isConnected || !fieldName(from) || from.dataset?.caretField) return false
  const before = stateOf(from)
  const stamp = stampOf(from)
  const server = to.value
  const saved = isSaved(from) ? server : before.saved
  // Not by this session's own save, which moves the rest of the stamp.
  const rebuilt = generationOf(before.stamp) !== generationOf(stamp)
  const rejoined = nonceOf(before.stamp) !== nonceOf(stamp)
  if (from !== focused && !(rejoined && left.has(from))) {
    const base = rejoined ? stamp : settled(from, before)
    note(from, {server, sent: server, saved, stamp, base})
    return false
  }

  // Nobody saved while the line was down, so the new process takes what this
  // page goes on sending (`own_generation/2` in the editor), and whatever the
  // input shows apart from the server's value is the person's own.
  const resumed = rejoined && !!savedOf(stamp) && savedOf(before.base) === savedOf(stamp)
  // What the text on screen stood on, as far as this server process can know.
  const basis = rejoined ? before.saved : before.server
  const clean = rejoined
    ? !from.validity?.badInput &&
      (from.value === server ||
        (!resumed && from.value === basis && before.base === before.stamp))
    : !unsent(from)

  if (clean) {
    const replaced = rebuilt && server !== basis && from.value !== server
    if (rebuilt) from.value = server
    const base = rejoined ? stamp : settled(from, before)
    note(from, {server, sent: from.value, saved, stamp, base})
    return replaced
  }

  if (rebuilt && !rejoined && from.value === server) {
    // The typing was on its way when the form was rebuilt, so the server
    // dropped it; it is only LiveView's copy of this input that still has it.
    note(from, {...before, stamp})
  } else {
    // `before.server`: the old process may have saved what it had from here
    // after the line dropped, unheard. Text it had and the page had no answer
    // to yet can't be told from another person's, and gets a banner it didn't
    // need. Accepted: nothing is lost.
    const unmoved = !rebuilt || server === basis || (rejoined && server === before.server)
    const onTop = resumed || (before.base === before.stamp && unmoved)
    note(from, {server, sent: server, saved, stamp, base: onTop ? stamp : before.base})
    if (rejoined && from.value !== server)
      kept.push({el: from, value: from.value, base: onTop ? null : before.base})
  }
  return false
}

// What the last reconnect kept, once.
function takeKept(form) {
  const last = kept
  kept = []
  return last.filter(({el}) => el.isConnected && el.form === form)
}

// The change about to go out is the page's own, sent again after a reconnect,
// and no sign that the person is there (`IdleSession.resent?/1`). Until they
// next do something (`FormFocus`).
export function markResent(form) {
  const mark = form?.querySelector("[name=_resent]")
  if (mark) mark.value = "true"
}
const PRESENT = ["keydown", "pointerdown", "input"]

// While an element waits for the answer to a push, LiveView patches a copy of
// it, kept in its private data, and brings that in with the answer. A rejoin
// (`dropPendingRefs` in its view.ts, 1.2.17) forgets the wait but not the copy,
// which then goes over the page with the element's next answer: a field back at
// its value from before the drop, to be posted with the next change.
function dropUnfinishedPatches(form) {
  const page = form.closest("[data-phx-session]") || form
  for (const el of [page, ...page.querySelectorAll("*")]) {
    if (!el.hasAttribute("data-phx-ref-lock")) delete el.phxPrivate?.["data-phx-ref-lock"]
  }
}

// A page with such text must not pass for one the next process can go on from,
// though its form is built from the same saved content (`form_stamp/4` in the
// editor). The server leaves the content out of the stamp once it shows the
// banner; the line can drop before it has. The next patch of the form puts the
// server's stamp back, and goes over every input again. A date that patch took
// away no longer counts, though its hook is only told after this.
function withholdContent(form) {
  if (behind || [...heldDates].some(hook => hook.el.isConnected)) withhold(form)
}
export function withhold(form) {
  const input = form.querySelector(STAMP)
  if (input) input.value = `${generationOf(input.value)}-`
}

// Read out, once, that the focused field changed under the person.
export function announceReplaced(form) {
  const region = form?.querySelector("#form-focus-status")
  if (!region) return
  // Emptied first: the same words again would not be a change to read out.
  region.textContent = ""
  setTimeout(() => (region.textContent = region.dataset.updated), 100)
}

// The field an input takes the lock of (`field_attrs/1` in the editor).
const lockOf = el =>
  el?.getAttribute?.("phx-focus") === "field_focus" ? el.getAttribute("phx-value-field") : null

// Tells the server which field holds unsent typing, or that none does. That is
// no field lock: `field_focus` / `field_blur` hold those, and the first is sent
// from here too (`lock`). On an element of its
// own beside the stamp, since LiveView holds back patches to a hook's element
// until the server has answered its push.
export const FormFocus = {
  mounted() {
    this.form = this.el.closest("form")
    this.onFocusIn = e => {
      noteFocus(e.target)
      if (e.target !== patching) this.lock(lockOf(e.target))
      this.report()
    }
    this.onInput = () => this.report()
    this.nonce = nonceOf(formStamp(this.form))
    this.onPatch = () => {
      notePatchEnd()
      this.unlockLost()
      noteSaved(document.activeElement)
      withholdContent(this.form)
      this.report()
      left.forEach(el => el.isConnected || left.delete(el))
      const nonce = nonceOf(formStamp(this.form))
      if (nonce !== this.nonce) {
        this.nonce = nonce
        left.clear()
        dropUnfinishedPatches(this.form)
      }
      // Once the patch, and a rejoin it is part of, is through: the replayed
      // form has been answered by then, and an input the patch hid still has
      // its focus.
      queueMicrotask(() => this.resend())
    }
    // A date of the person's own that went with the old process's input
    // (assets/js/utc_datetime.js): under a stamp this one doesn't know.
    this.onLost = ({detail: {field, nonce}}) => this.push(field, `${nonce}-`).catch(() => {})
    this.onCleared = () => this.pushEvent("date_cleared", {}).catch(() => {})
    // After LiveView's own blur handling, which sends the typing first.
    this.onFocusOut = e => {
      const {target} = e
      // Some browsers send the blur of an input that a patch moves. LiveView
      // listens on the window and would send the `phx-blur`.
      if (target === patching && lockOf(target)) {
        e.stopPropagation()
        this.held = target
      }
      if (fieldName(target) && !target.dataset?.caretField) left.add(target)
      setTimeout(() => this.report())
    }
    this.onPresent = e => {
      if (e.isTrusted) this.form.querySelector("[name=_resent]").value = ""
    }
    PRESENT.forEach(name => window.addEventListener(name, this.onPresent, true))
    this.form.addEventListener("focusin", this.onFocusIn)
    this.form.addEventListener("focusout", this.onFocusOut)
    this.form.addEventListener("input", this.onInput)
    // Every patch, for the one that shows the typing arrived and the one that
    // follows a reconnect: that server process knows nothing yet, and the
    // stamp's nonce says it is a new one.
    window.addEventListener("phx:update", this.onPatch)
    window.addEventListener("kiln:unsent-lost", this.onLost)
    window.addEventListener("kiln:date-cleared", this.onCleared)
    noteFocus(document.activeElement)
    this.lockFocused()
    this.report()
  },
  destroyed() {
    this.form.removeEventListener("focusin", this.onFocusIn)
    this.form.removeEventListener("focusout", this.onFocusOut)
    this.form.removeEventListener("input", this.onInput)
    PRESENT.forEach(name => window.removeEventListener(name, this.onPresent, true))
    window.removeEventListener("phx:update", this.onPatch)
    window.removeEventListener("kiln:unsent-lost", this.onLost)
    window.removeEventListener("kiln:date-cleared", this.onCleared)
  },
  reconnected() {
    dropUnfinishedPatches(this.form)
    // In no field any more: the old process may not have been told.
    if (!this.lockFocused()) this.pushEvent("field_blur", {_resent: "true"}).catch(() => {})
  },
  // `phx-focus` sends the same, but shares the input's debounce: typing that
  // starts within it takes the place of the focus, and no lock is taken (#3978).
  lock(field, mark = {}) {
    if (field) this.pushEvent("field_focus", {field, ...mark}).catch(() => {})
  },
  // No focus event says so to a process that starts under a field in use. In a
  // window or tab that is not the one in use the input is still the active
  // element, but its blur gave the lock up, and coming back focuses it again.
  // Marked as sent by the page itself: nobody need be there (`markResent`).
  lockFocused() {
    const el = document.activeElement
    if (!document.hasFocus() || !this.form.contains(el)) return null
    // The text itself: a toolbar button beside it holds no lock.
    const text = el.closest("[data-lock-field] .ProseMirror")
    const field = lockOf(el) || text?.closest("[data-lock-field]").dataset.lockField
    this.lock(field, {_resent: "true"})
    return field
  },
  // The blur held back during a patch, for an input the patch did not give its
  // focus back: it took it off the page, say.
  unlockLost() {
    const el = this.held
    this.held = null
    if (el && el !== document.activeElement)
      this.pushEvent("field_blur", {field: lockOf(el), _resent: "true"}).catch(() => {})
  },
  // The new process never had the typing this page kept, and leaving the field
  // would send nothing, so it goes as if typed now: LiveView's debounce then
  // sends it on a blur too. Over a value someone else changed, the server is
  // told of that first: it goes into conflict, saves nothing, and its form
  // takes the text all the same, so leaving the field does not lose it (#3972).
  //
  // One that has been left goes at once, which LiveView's debounce does on a
  // blur: the answer to the first would put the saved value over it again.
  resend() {
    const last = takeKept(this.form)
    if (!last.length) return
    markResent(this.form)
    for (const {el, value, base} of last) {
      if (el.value !== value) el.value = value
      if (base) this.push(fieldName(el), base).catch(() => {})
    }
    for (const {el} of last) {
      el.dispatchEvent(new Event("input", {bubbles: true}))
      if (el !== document.activeElement) el.dispatchEvent(new Event("blur"))
    }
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
