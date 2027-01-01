// The one confirmation dialog, in place of the browser's own box.
//
// A control asks through attributes, so a template needs no hook or state:
//
//   data-confirm          the question; nothing is asked when it is absent
//   data-confirm-action   what the confirming button says ("Delete menu")
//   data-confirm-dismiss  the other button, where "Cancel" would be ambiguous
//   data-confirm-danger   present when the action destroys or withdraws
//                         something: a red button, and focus starts on the other
//
// phoenix_html announces each click as `phoenix.link.click` and drops the click
// when that is prevented; its own listener is what opens `window.confirm`. Ours
// runs first (capture), stops that one, opens the dialog, and clicks the control
// again once the person agrees. LiveView and native submits then see an ordinary
// click.
//
// The `<dialog>` is rendered by `Layouts.confirm_dialog/1` in the root layout,
// outside every LiveView, so a patch can't close it. Without it (a page with its
// own root layout) phoenix_html still asks, in the browser's box: never not at
// all.
//
// `window.confirm` stopped the page while it was open; a dialog doesn't. The
// server can patch the control meanwhile, and LiveView may reuse the node for
// another row. So what the control would do is noted when the question is asked,
// and compared before it is done.

// Titles longer than this read badly in bold.
const TITLE_MAX = 140

// The opening question, up to a "?" that ends a word and isn't inside quotes
// (a page may be titled “Who? Me”).
const QUESTION = /^((?:[^?“”«»]|“[^”]*”|«[^»]*»|\?(?!\s|$))+\?)(?:\s+([\s\S]*))?$/

// "Delete this menu? Its items go too." is a title and a body. A message that
// doesn't open with its question is all body, under the name of the action.
export function splitMessage(message, action) {
  const text = message.trim()
  const match = QUESTION.exec(text)
  if (match && match[1].length <= TITLE_MAX) return {title: match[1], body: match[2] || ""}
  return {title: action, body: text}
}

const DOES = /^(phx-(click|submit|target|value-.+)|href|data-(to|method|confirm|phx-link)|type|name|value|form)$/

// What a click on `el` would do, as a string to compare.
export function effectOf(el) {
  const attributes = Array.from(el.attributes)
    .filter(({name}) => DOES.test(name))
    .map(({name, value}) => [name, value])
    .sort(([a], [b]) => (a < b ? -1 : 1))
  const submits = el.form && el.type === "submit"
  const fields = submits
    ? Array.from(new FormData(el.form), ([name, value]) => [name, String(value)])
    : []
  return JSON.stringify([attributes, fields])
}

let pending = null
let replayed = null

// True while an agreed click runs again, so that nothing asks a second time.
export const replaying = () => replayed !== null

function replay(el) {
  replayed = el
  try {
    el.click()
  } finally {
    replayed = null
  }
}

const parts = dialog => ({
  title: dialog.querySelector("[data-confirm-title]"),
  body: dialog.querySelector("[data-confirm-body]"),
  accept: dialog.querySelector("[data-confirm-accept]"),
  cancel: dialog.querySelector("[data-confirm-cancel]"),
})

function show(dialog, {title, body}) {
  const at = parts(dialog)
  at.title.textContent = title
  at.body.textContent = body
  at.body.hidden = !body
  if (body) dialog.setAttribute("aria-describedby", at.body.id)
  else dialog.removeAttribute("aria-describedby")
}

// Asks about `el`. Answers false when there is no dialog to ask in, and the
// caller falls back to the browser's box.
export function ask(el, {message, action, dismiss, danger}) {
  const dialog = document.getElementById("confirm-dialog")
  if (!dialog || typeof dialog.showModal !== "function") return false
  if (dialog.open) return true

  const at = parts(dialog)
  const verb = action || dialog.dataset.action
  show(dialog, splitMessage(message, verb))
  at.accept.textContent = verb
  at.accept.hidden = false
  at.accept.className = `btn ${danger ? "btn-danger-fill" : "btn-primary"}`
  at.cancel.textContent = dismiss || dialog.dataset.dismiss

  pending = {el, effect: effectOf(el)}
  dialog.showModal()
  ;(danger ? at.cancel : at.accept).focus()
  return true
}

// Focus goes back to the control, or to the button that opens the menu it is in,
// since the dialog closed that menu. The browser would do the first by itself,
// but only for what had focus, and Safari doesn't focus a button on a click.
function returnFocus(el) {
  const menu = el.closest("[popover]")
  const opener =
    menu &&
    Array.from(document.querySelectorAll(`[popovertarget="${CSS.escape(menu.id)}"]`)).find(
      button => !menu.contains(button),
    )
  ;(opener || el).focus()
}

function accept(dialog) {
  if (!pending) return
  const {el, effect} = pending
  if (!el.isConnected || el.disabled || effectOf(el) !== effect) {
    const at = parts(dialog)
    pending = null
    show(dialog, {title: at.title.textContent, body: dialog.dataset.stale})
    at.accept.hidden = true
    at.cancel.textContent = dialog.dataset.close
    at.cancel.focus()
    return
  }
  pending = null
  dialog.close()
  returnFocus(el)
  replay(el)
}

function wire(dialog) {
  const at = parts(dialog)
  // The second click of a double click on the control is not an answer.
  at.accept.addEventListener("click", e => e.detail > 1 || accept(dialog))
  at.cancel.addEventListener("click", () => dialog.close())
  dialog.addEventListener("close", () => {
    if (!pending) return
    const {el} = pending
    pending = null
    if (el.isConnected) returnFocus(el)
  })
  dialog.addEventListener("keydown", e => {
    // Nor is the key still held down from pressing it.
    if (e.repeat && (e.key === "Enter" || e.key === " ")) e.preventDefault()
  })
  // The page underneath must not act on these: Escape would also close the
  // drawer the control sits in, and any click counts as "away" from a menu.
  for (const type of ["click", "mousedown", "keydown", "keyup"]) {
    dialog.addEventListener(type, e => e.stopPropagation())
  }
  // The server moved the person to another page.
  window.addEventListener("phx:navigate", () => {
    if (pending && !pending.el.isConnected) dialog.close()
  })
}

export function initConfirmDialog() {
  const dialog = document.getElementById("confirm-dialog")
  if (dialog) wire(dialog)

  window.addEventListener("phoenix.link.click", e => {
    const el = e.target
    const message = el.getAttribute("data-confirm")
    if (!message) return
    if (replayed === el) return e.stopImmediatePropagation()

    const asked = ask(el, {
      message,
      action: el.dataset.confirmAction,
      dismiss: el.dataset.confirmDismiss,
      danger: el.hasAttribute("data-confirm-danger"),
    })
    if (!asked) return
    e.preventDefault()
    e.stopImmediatePropagation()
  }, true)
}
