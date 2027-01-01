// Whether the page is being sent away with nothing on it to lose (#3941).
//
// `UnsavedGuard` (app.js) asks before the page unloads while the editor form is
// dirty. The form also counts as dirty for as long as another editor saves this
// tab's text for it, which costs the person nothing. The collaboration code
// (collab.js) knows that case; it is loaded only when an editor joins a room,
// so what it finds is left here for the guard to ask.
let check = () => false

// `nothingToLose` is asked when the page unloads, not now.
export const letGoWhen = nothingToLose => (check = nothingToLose)
export const mayGo = () => check()

// Text the collaboration room has not confirmed, which is in this page's copy
// and maybe nowhere else. Found out the same way.
let unshared = () => false
export const countUnshared = any => (unshared = any)
export const hasUnshared = () => unshared()

// Whether the page stays put because its live connection is refused and it holds
// something unsaved (./live_refusal.js). Nothing can be saved until that ends.
let held = false
export const holdPage = on => (held = on)
export const pageHeld = () => held

// Keep typing out of a page that is on its way out: nothing would save it.
// Keys pressed elsewhere, and the browser's own shortcuts, go on working: a
// slow server can take a while.
const EDITABLE = "input, textarea, select, [contenteditable]"
const swallow = event => {
  if (event.type === "keydown") {
    if (event.metaKey || event.ctrlKey || !event.target.closest?.(EDITABLE)) return
  }
  event.preventDefault()
}
export const freeze = on =>
  ["beforeinput", "keydown", "cut", "paste", "drop"].forEach(type =>
    on
      ? document.addEventListener(type, swallow, {capture: true})
      : document.removeEventListener(type, swallow, {capture: true})
  )
