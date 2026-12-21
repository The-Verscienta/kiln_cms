import {fieldName, formStamp, unsent} from "./form_focus.js"
import {instant} from "./utc_datetime.js"

// What the content editor's page holds that no save has (#3972).
//
// After a reconnect LiveView renders the saved record over the page and
// replays the form as it stood to the new server process. That process can't
// tell the person's unsaved text from a page that is merely older than the
// record, so the page says which inputs differ from the last saved values, in
// the hidden `_form_unsaved` input the replay carries
// (`KilnCMSWeb.ContentEditor.UnsavedList` reads it).
//
// Kept up to date by every change and every patch, not when the line drops:
// the copy LiveView replays can be taken before any hook hears of it.

// Per input, the values it held when the server last rendered it. Not read off
// the element later: LiveView leaves a focused textarea's default alone, and a
// hidden input's default follows whatever a script writes to it.
const rendered = new WeakMap()

// Inputs of a panel with state of its own, which the form's `data-dirty` says
// nothing about: what they first held stays what they are compared with.
const OWN_STATE = /^(_kiln_ref_new|_kiln_reverse_link)\[/
const CARD = /^_kiln_inline\[|^markdown_source$/
const FIELD = /^(form|col_child)\[/

// AshPhoenix's own inputs (`_touched`), a block's id, and the HTML copy of a
// rich-text block, whose text goes to the server by itself (rich_text.js).
const PLUMBING = /\[(_[^\]]*|id|legacy_html)\]$/

const SLUG = "form[slug]"

const options = (el, attribute) => {
  const all = [...el.options]
  const chosen = all.filter(option => option[attribute])
  // The browser shows the first choice of a list that marks none.
  const shown = chosen.length || el.multiple ? chosen : all.filter(o => !o.disabled).slice(0, 1)
  return (el.multiple ? shown : shown.slice(-1)).map(option => option.value)
}

// The value as the input gives it back: the browser turns a textarea's CRLF
// into LF and strips line breaks from an input.
function shown(el, value) {
  if (value === el.value) return value
  const probe = el.cloneNode(false)
  probe.value = value
  return probe.value
}

const isDate = el => el.hasAttribute("data-utc-input")

// What an input posts, as a list: none for an unchecked box.
export function valuesNow(el) {
  if (["checkbox", "radio"].includes(el.type)) return el.checked ? [el.value] : []
  if (el.tagName === "SELECT") return options(el, "selected")
  return [isDate(el) ? instant(el.value) : el.value]
}

// The same as the markup has it, whatever was typed since.
export function valuesRendered(el) {
  if (["checkbox", "radio"].includes(el.type)) return el.defaultChecked ? [el.value] : []
  if (el.tagName === "SELECT") return options(el, "defaultSelected")
  // LiveView does not patch a date (assets/js/utc_datetime.js); its host says.
  if (isDate(el)) return [instant(el.closest("[data-saved-value]")?.dataset.savedValue)]
  return [shown(el, el.defaultValue)]
}

// From LiveSocket's `onBeforeElUpdated`, for the inputs LiveView is about to
// leave alone too.
export function noteRendered(from, to) {
  if (["INPUT", "TEXTAREA", "SELECT"].includes(from.tagName)) rendered.set(from, valuesRendered(to))
}

const counts = name =>
  !!name &&
  (FIELD.test(name) || CARD.test(name) || OWN_STATE.test(name)) &&
  !PLUMBING.test(name)

// Each name's values over all the inputs that share it. A disabled input posts
// nothing, so its name has none to compare.
function byName(form, read) {
  const values = new Map()
  const disabled = new Set()
  for (const el of form.elements) {
    if (!counts(el.name)) continue
    if (el.matches(":disabled")) disabled.add(el.name)
    values.set(el.name, [...(values.get(el.name) || []), ...read(el)])
  }
  disabled.forEach(name => values.delete(name))
  return values
}

function renderedValues(el) {
  if (isDate(el)) return valuesRendered(el)
  if (!rendered.has(el)) rendered.set(el, valuesRendered(el))
  return rendered.get(el)
}

// The blocks in order, each followed by its columns' children, with a "|"
// ahead of every column (`UnsavedList.structure/2`).
export const structureOf = form =>
  [
    ...form.querySelectorAll(
      "#blocks-sortable > [data-block-id], [data-col-list], [data-child-id]",
    ),
  ].map(el => el.dataset.childId || el.dataset.blockId || "|")

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)

export const FormUnsaved = {
  mounted() {
    this.form = this.el.form
    this.onChange = () => this.write()
    this.onPatch = () => {
      this.note()
      this.write()
    }
    this.form.addEventListener("input", this.onChange)
    this.form.addEventListener("change", this.onChange)
    this.form.addEventListener("kiln:moved", this.onChange)
    window.addEventListener("phx:update", this.onPatch)
    // From a rich-text block's editor that went with words typed offline in it.
    this.onLost = () => {
      if (this.form.isConnected) this.pushEvent("rich_text_superseded", {}).catch(() => {})
    }
    window.addEventListener("kiln:rich-text-lost", this.onLost)
    // A form that is dirty as it appears (a new document's first title) has
    // nothing saved to compare with, so everything in it counts.
    this.saved = new Map()
    this.structure = []
    this.onPatch()
  },
  destroyed() {
    this.form.removeEventListener("input", this.onChange)
    this.form.removeEventListener("change", this.onChange)
    this.form.removeEventListener("kiln:moved", this.onChange)
    window.removeEventListener("phx:update", this.onPatch)
    window.removeEventListener("kiln:rich-text-lost", this.onLost)
  },
  // With nothing unsaved, what the server rendered is what was saved.
  note() {
    const now = byName(this.form, renderedValues)
    const clean = this.form.dataset.dirty !== "true"
    const saved = new Map(clean ? [] : this.saved)
    for (const [name, values] of now) {
      if (OWN_STATE.test(name)) saved.set(name, this.saved.get(name) || values)
      else if (clean || (CARD.test(name) && !saved.has(name))) saved.set(name, values)
    }
    if (clean) {
      this.structure = structureOf(this.form)
      // The server may have stored the text under the caret otherwise, trimmed
      // say, and LiveView leaves it on screen.
      const el = document.activeElement
      if (el?.form === this.form && saved.has(el.name) && fieldName(el) && !unsent(el))
        saved.set(el.name, valuesNow(el))
    }
    this.saved = saved
  },
  // The names whose values are not the saved ones, removed rows included.
  names() {
    const now = byName(this.form, valuesNow)
    const names = [...now.keys()].filter(name => !same(now.get(name), this.saved.get(name)))
    for (const name of this.saved.keys()) {
      if (FIELD.test(name) && !now.has(name) && !this.form.elements[name]) names.push(name)
    }
    return names.filter(name => name !== SLUG || this.slugTyped())
  },
  // Until the person sets it, the slug follows the title on the server, which
  // works it out again.
  slugTyped() {
    if (this.el.dataset.slugTyped === "true") return true
    const slug = this.form.elements[SLUG]
    return !!slug && !same(valuesNow(slug), renderedValues(slug))
  },
  write() {
    const names = this.names()
    const structure = structureOf(this.form)
    const el = document.activeElement
    const focused = el?.form === this.form && names.includes(fieldName(el)) ? fieldName(el) : null
    this.el.value = JSON.stringify({
      names,
      focused,
      structure: same(structure, this.structure) ? null : structure,
    })
  },
}

// Whether the page holds something no save has, by its own account: text typed
// while the line is down, which `data-dirty` can't know of.
export function hasUnsaved(form) {
  try {
    const {names, structure} = JSON.parse(form.querySelector("#form-unsaved").value)
    return names.length > 0 || !!structure
  } catch (_) {
    return false
  }
}

// For LiveSocket's connect params: the editor page a new server process takes
// over. Nothing on a first visit, where the hook has not run yet, nor for the
// socket itself, which asks for the same params without a view.
export function editorPage(view) {
  const list = view?.querySelector("#form-unsaved")
  if (!list || list.value === "unknown") return {}
  const versions = JSON.parse(list.dataset.versions || "{}")
  return {editor: {...versions, nonce: formStamp(list.form)?.split("-")[0]}}
}
