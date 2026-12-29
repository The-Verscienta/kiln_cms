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
//
// How the line dropped does not matter either. A page is away from the moment
// it asks for a new process (`editorPage`) until its form shows that process's
// stamp, whatever ended the old one.

// Per input, the values it held when the server last rendered it. Not read off
// the element later: LiveView leaves a focused textarea's default alone, and a
// hidden input's default follows whatever a script writes to it.
const rendered = new WeakMap()

// And the ones an `OWN_STATE` input held first. By input, not by name: two open
// panels can have the same.
const first = new WeakMap()

// Inputs of a panel with state of its own, which the form's `data-dirty` says
// nothing about: what they first held stays what they are compared with.
const OWN_STATE =
  /^(_kiln_ref_new|_kiln_reverse_link)\[|^(comment_body|assist_instruction|new_category_name|task_(assignee_id|due_on|note|auto_complete)|release_(target|action))$/
const CARD = /^_kiln_inline\[|^markdown_source$/
const FIELD = /^(form|col_child)\[/

// AshPhoenix's own inputs (`_touched`), a block's id, and the HTML copy of a
// rich-text block, whose text is listed by itself (`trackText`). Custom fields
// and columns can have those two names.
const PLUMBING = /\[_[^\]]*\]$|^form\[blocks\]\[\d+\]\[(id|legacy_html)\]$/

// How often a replay that got no answer is tried again. LiveView never does:
// if the line drops before the answer, or the replay ends the process, it
// takes the form for one that can't be recovered, for as long as the page is
// open (`pendingForms` in its view.ts, 1.2.17).
const RETRIES = 3

// What the replay may take up, in characters of the form as LiveView posts it,
// percent-encoded: a Cyrillic letter is six. The server closes the line on a
// message over 8 MB (Bandit's `max_frame_size`), and would on every retry.
const MAX_REPLAY = 7_000_000

const postedLength = form => new URLSearchParams(new FormData(form)).toString().length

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

// The rich-text blocks' hooks (app.js), and the page's own.
const texts = new Set()
export const trackText = hook => texts.add(hook)
export const forgetText = hook => texts.delete(hook)
let current = null

const textsOf = form => [...texts].filter(hook => hook.el.closest("form") === form)
const unsavedTexts = form => textsOf(form).filter(hook => hook.unsavedText?.())

// Whether the page is between two server processes.
export const isAway = () => !!current?.away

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
  if (!["INPUT", "TEXTAREA", "SELECT"].includes(from.tagName)) return
  rendered.set(from, valuesRendered(to))
  // A list that marks no choice has none made in it, whatever comes first now.
  if (to.tagName === "SELECT" && ![...to.options].some(o => o.defaultSelected)) first.delete(from)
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

// What the server last had in it, also where LiveView left the element alone.
export function renderedValues(el) {
  if (isDate(el)) return valuesRendered(el)
  if (!rendered.has(el)) rendered.set(el, valuesRendered(el))
  return rendered.get(el)
}

function savedValues(el) {
  if (!OWN_STATE.test(el.name)) return renderedValues(el)
  if (!first.has(el)) first.set(el, renderedValues(el))
  return first.get(el)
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
    current = this
    this.form = this.el.form
    this.nonces = [this.nonce()]
    this.onChange = () => this.write()
    // Every document in full is only worth it while the page is away.
    this.onTyped = () => this.away && this.write()
    this.onPatch = () => {
      this.note()
      this.write()
      // Once the patch, and the join it is part of, is through: the answer to
      // the replay comes in another, right after the first.
      if (this.nonce() !== this.nonces[0]) queueMicrotask(() => this.back())
    }
    // Which field has focus is part of the list.
    this.form.addEventListener("focusin", this.onChange)
    this.form.addEventListener("focusout", this.onChange)
    this.form.addEventListener("kiln:typed", this.onTyped)
    this.form.addEventListener("input", this.onChange)
    this.form.addEventListener("change", this.onChange)
    this.form.addEventListener("kiln:moved", this.onChange)
    this.form.addEventListener("kiln:put-back", this.onChange)
    window.addEventListener("phx:update", this.onPatch)
    // From a rich-text block's editor that went with unsaved words in it. The
    // one in its place has them if the replay did.
    this.onLost = ({detail: {id, text}}) =>
      setTimeout(() => {
        const host = [...this.form.querySelectorAll("[phx-hook=RichText]")].find(
          el => el.dataset.blockId === id,
        )
        if (this.form.isConnected && (!host || textOf(host.dataset.content) !== squeeze(text)))
          this.pushEvent("rich_text_superseded", {}).catch(() => {})
      })
    window.addEventListener("kiln:rich-text-lost", this.onLost)
    this.handleEvent("kiln:undecided", ({send_again}) => send_again && this.sendAgain())
    // A form that is dirty as it appears (a new document's first title) has
    // nothing saved to compare with, so everything in it counts.
    this.saved = new Map()
    this.structure = []
    this.onPatch()
  },
  destroyed() {
    if (current === this) current = null
    this.form.removeEventListener("focusin", this.onChange)
    this.form.removeEventListener("focusout", this.onChange)
    this.form.removeEventListener("kiln:typed", this.onTyped)
    this.form.removeEventListener("input", this.onChange)
    this.form.removeEventListener("change", this.onChange)
    this.form.removeEventListener("kiln:moved", this.onChange)
    this.form.removeEventListener("kiln:put-back", this.onChange)
    window.removeEventListener("phx:update", this.onPatch)
    window.removeEventListener("kiln:rich-text-lost", this.onLost)
  },
  nonce() {
    return formStamp(this.form)?.split("-")[0]
  },
  // Asking for a new process, which `forms` says LiveView would replay to.
  leave(forms) {
    if (!this.away) this.tries = 0
    this.away = true
    if (forms?.has(this.form.id) && this.tries++ < RETRIES) forms.delete(this.form.id)
    this.write()
    this.forms = forms
  },
  // The process here has dropped what the page sent it, waiting for an answer
  // about the person's role (`KilnCMSWeb.RoleExpiry`), and asks for it all: what
  // a replay brings, and what has a change event of its own beside the form's. In
  // one go, so that LiveView holds back what the first answer draws until the
  // last is in.
  sendAgain() {
    this.write(true)
    // `execJS` takes commands only, not the bare name of an event.
    const change = (el, event) => {
      const js = event.startsWith("[") ? event : JSON.stringify([["push", {event}]])
      this.liveSocket.execJS(el, js, "change")
    }
    const now = byName(this.form, valuesNow)
    const own = this.names(now).flatMap(name =>
      [...this.form.elements].filter(el => el.name === name && el.getAttribute("phx-change")),
    )
    change(this.el, "recover_form")
    own.forEach(el => change(el, el.getAttribute("phx-change")))
    textsOf(this.form).forEach(hook => hook.sendAgain?.())
    this.write()
  },
  // On the new process's page. Without its answer the saved record is on screen
  // where the text was, except where the browser kept it.
  back() {
    const nonce = this.nonce()
    if (nonce === this.nonces[0]) return
    const held = this.held
    this.nonces = [nonce, ...this.nonces].slice(0, 5)
    this.away = false
    this.forms?.delete(this.form.id)
    this.write()
    if (this.el.dataset.replayed === "true") return
    // `FormFocus` may only now put some of it back. A rich-text block sends its
    // own words again, or says that it couldn't (`onLost`).
    setTimeout(() => {
      if (this.form.isConnected && this.lost(held))
        this.pushEvent("recover_failed", {}).catch(() => {})
    })
  },
  lost({typed, structure}) {
    const now = byName(this.form, valuesNow)
    return (
      [...typed].some(([name, values]) => !same(values, now.get(name))) ||
      (!!structure && !same(structure, structureOf(this.form)))
    )
  },
  // With nothing unsaved, what the server rendered is what was saved.
  note() {
    const now = byName(this.form, savedValues)
    const clean = this.form.dataset.dirty !== "true"
    const saved = new Map(clean ? [] : this.saved)
    for (const [name, values] of now) {
      if (clean || OWN_STATE.test(name) || (CARD.test(name) && !saved.has(name)))
        saved.set(name, values)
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
  names(now) {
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
  write(inFull = this.away) {
    const now = byName(this.form, valuesNow)
    const names = this.names(now)
    const blocks = structureOf(this.form)
    const structure = same(blocks, this.structure) ? null : blocks
    // Not from a page the new process is already rendering over.
    if (this.nonce() === this.nonces[0])
      this.held = {typed: new Map(names.map(name => [name, now.get(name)])), structure}
    const el = document.activeElement
    const focused = el?.form === this.form && names.includes(fieldName(el)) ? fieldName(el) : null
    const docs = inFull
      ? unsavedTexts(this.form).map(({el, editor}) => [el.dataset.blockId, editor.getJSON()])
      : []
    const list = texts => JSON.stringify({names, focused, texts, structure})
    this.el.value = list(Object.fromEntries(docs))
    // The rest still comes back, and the blocks send their words themselves.
    if (docs.length && postedLength(this.form) > MAX_REPLAY) this.el.value = list({})
  },
}

const squeeze = text => text.replace(/\s+/g, "")
function textOf(html) {
  const template = document.createElement("template")
  template.innerHTML = html || ""
  return squeeze(template.content.textContent)
}

// Whether the page holds something no save has, by its own account: text typed
// while the line is down, which `data-dirty` can't know of.
export function hasUnsaved(form) {
  if (unsavedTexts(form).length) return true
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
  if (!list || list !== current?.el || list.value === "unknown") return {}
  // LiveView's own record of the element: no public API says what it replays.
  current.leave(view.phxPrivate?.view?.pendingForms)
  return {editor: {...JSON.parse(list.dataset.versions || "{}"), nonces: current.nonces}}
}
