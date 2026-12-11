// The shared `Clipboard` hook: a Copy button with `data-clipboard-text` (#2348).
//
// The async Clipboard API is refused on a page not served over HTTPS (other
// than localhost), when clipboard access is blocked, and is missing from older
// browsers. Before #2348 the hook pushed "copied" on success and did nothing
// otherwise, so a refused copy looked like a click that never happened.
//
// Now a refused write falls back to the legacy `execCommand("copy")`, which
// still works on plain HTTP within the click. If that fails too, the hook
// selects the copied text where the page shows it, so Ctrl+C / ⌘C copies it,
// and pushes "copy_failed" with `{selected}`; every LiveView answers that
// with a flash through `KilnCMSWeb.ClipboardFeedback`, so a view needs no
// clause of its own.
//
// Where the text is on screen: the element `data-clipboard-select` names (a
// CSS selector), or else an input, textarea or code-like element near the
// button whose value or text is exactly the copied text.

const SHOWN = "input, textarea, code, pre, kbd, samp, [data-clipboard-source]"
// How far up from the button to look: far enough for a row whose Copy button
// and value sit in sibling wrappers (the mail DNS records), close enough not
// to pick up the same text from another row.
const LEVELS = 3

// Resolves true once `text` is on the clipboard, false when every way of
// putting it there was refused. `restoreFocus` gets focus back after the
// legacy path borrows it for its scratch textarea.
export async function copyText(text, {clipboard, doc, restoreFocus}) {
  if (clipboard && typeof clipboard.writeText === "function") {
    try {
      await clipboard.writeText(text)
      return true
    } catch (_refused) {
      // fall through to the legacy path
    }
  }

  return legacyCopy(text, doc, restoreFocus)
}

export function legacyCopy(text, doc, restoreFocus) {
  if (!doc || !doc.body || typeof doc.execCommand !== "function") return false

  const area = doc.createElement("textarea")
  area.value = text
  area.setAttribute("readonly", "")
  area.setAttribute("aria-hidden", "true")
  area.style.position = "fixed"
  area.style.top = "0"
  area.style.left = "-9999px"
  area.style.opacity = "0"
  doc.body.appendChild(area)

  let ok = false
  try {
    area.select()
    ok = doc.execCommand("copy") === true
  } catch (_refused) {
    ok = false
  } finally {
    area.remove()
    if (restoreFocus && typeof restoreFocus.focus === "function") restoreFocus.focus()
  }
  return ok
}

// The element on the page that shows `text`, or null.
export function findShownText(button, text, doc) {
  const selector = button.dataset && button.dataset.clipboardSelect
  if (selector) {
    try {
      return doc.querySelector(selector)
    } catch (_badSelector) {
      return null
    }
  }

  const wanted = text.trim()
  if (wanted === "") return null

  let scope = button.parentElement
  for (let level = 0; scope && level < LEVELS; level++, scope = scope.parentElement) {
    for (const el of scope.querySelectorAll(SHOWN)) {
      if (el === button || button.contains(el)) continue
      if (shown(el).trim() === wanted) return el
    }
  }
  return null
}

const isField = el => el.tagName === "INPUT" || el.tagName === "TEXTAREA"
const shown = el => (isField(el) ? el.value || "" : el.textContent || "")

// Selects the shown copy of `text` so the user can copy it by hand. True when
// something was selected.
export function selectShownText(button, text, doc, win) {
  const el = findShownText(button, text, doc)
  if (!el) return false

  try {
    if (isField(el)) {
      el.focus()
      el.select()
    } else {
      const range = doc.createRange()
      range.selectNodeContents(el)
      const selection = win.getSelection()
      selection.removeAllRanges()
      selection.addRange(range)
    }
    return true
  } catch (_cannotSelect) {
    return false
  }
}

export const Clipboard = {
  mounted() {
    this.el.addEventListener("click", () => {
      const text = this.el.dataset.clipboardText || ""

      copyText(text, {clipboard: navigator.clipboard, doc: document, restoreFocus: this.el}).then(
        (copied) => {
          if (copied) {
            this.pushEvent("copied", {})
          } else {
            this.pushEvent("copy_failed", {selected: selectShownText(this.el, text, document, window)})
          }
        },
      )
    })
  },
}
