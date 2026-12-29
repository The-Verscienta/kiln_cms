// What was typed into a page edited in place (`InContextEditLive`), or into the
// pane beside one (`PresentationLive`), and is not saved yet. Its regions belong to
// the browser (`phx-update="ignore"`), so text the server did not take stays on
// screen looking like the rest. This keeps it, and brings it when the server asks
// (`kiln:undecided`, `KilnCMSWeb.PageHold`) or a new process has taken over after a
// reconnect. Text the server refuses then, because somebody else saved over what it
// was typed over, is forgotten: it must not come back over theirs later.

// The regions on the page: hooks with `read()`, the text as it is pushed.
const regions = new Set()
// Block id -> {value, version, taken}: typed and not known to be saved. `taken`
// is whether the server has it, `version` the record it was typed over, or that
// the page's process had when it took the text in.
const unsaved = new Map()
// The record the regions show. They stay as they were while the page is away.
let shown
// From the line dropping until the process that took over has judged what it was
// sent. Nothing else goes to it before that: it could not tell what the text was
// typed over.
let away = false
// How many `resend_blocks` that process has yet to answer. None while the line is down.
let asked = 0
// The mounted `InlineUnsaved`.
let bar = null

const SAVE = {click: "[phx-click=save]", submit: "[phx-submit=save]"}

// Ahead of LiveView, which listens on the window too: text only noted so far has to
// reach the process before a save moves the record on from what it was typed over.
function beforeSave({type, target}) {
  if (asked && target?.closest?.(SAVE[type]) && bar.untaken().length) bar.settle()
}

const idOf = hook => hook.el.dataset.kilnBlockId

function note(hook) {
  const entry = {value: hook.read(), version: shown, taken: false}
  unsaved.set(idOf(hook), entry)
  return entry
}

const mark = (id, entry) => {
  if (unsaved.get(id) !== entry) return
  entry.taken = true
  entry.version = bar?.el.dataset.version
}

export const trackRegion = hook => regions.add(hook)

// Whether a page loaded again would lack something typed here.
export const inlineUnsaved = () => unsaved.size > 0 || [...regions].some(hook => hook._debounce)

// Typed into: pushed once the person pauses.
export function regionTyped(hook) {
  hook.typed = true
  clearTimeout(hook._debounce)
  hook._debounce = setTimeout(() => pushRegion(hook), 600)
}

export function pushRegion(hook) {
  clearTimeout(hook._debounce)
  hook._debounce = null
  if (away) {
    if (hook.typed) note(hook)
    return
  }
  const id = idOf(hook)
  // A region only looked at has nothing to bring back.
  const entry = hook.typed ? note(hook) : {value: hook.read()}
  const [event, payload] = hook.push?.(entry.value) ?? ["update_block", {id, value: entry.value}]
  // Not called back when the line is down.
  hook.pushEvent(event, payload, reply => {
    if (reply?.taken) mark(id, entry)
  })
}

export function forgetRegion(hook) {
  // Replaced by the new process's page before what was typed went out.
  if (away && hook._debounce) note(hook)
  clearTimeout(hook._debounce)
  hook._debounce = null
  regions.delete(hook)
}

// On the bar that says whether everything is saved.
export const InlineUnsaved = {
  mounted() {
    bar = this
    shown = this.el.dataset.version
    unsaved.clear()
    away = false
    asked = 0
    for (const type in SAVE) window.addEventListener(type, beforeSave, true)
    this.handleEvent("kiln:undecided", ({send_again}) => send_again && this.sendAgain())
    this.handleEvent("kiln:stored", stored => this.ownSave(stored))
  },
  updated() {
    if (away) return
    const {state, version} = this.el.dataset
    shown = version
    // Where all of them are on the page, one that is not was removed.
    const removed = id =>
      document.getElementById("in-context-blocks") && !document.getElementById(`block-wrap-${id}`)
    for (const [id, entry] of unsaved)
      if ((entry.taken && state === "saved") || removed(id)) unsaved.delete(id)
  },
  disconnected() {
    away = true
    asked = 0
  },
  reconnected() {
    // The process that had them is gone.
    for (const entry of unsaved.values()) entry.taken = false
    this.settle()
  },
  destroyed() {
    if (bar !== this) return
    for (const type in SAVE) window.removeEventListener(type, beforeSave, true)
    bar = null
    unsaved.clear()
    away = false
    asked = 0
  },
  // The page's own save moved the record on, and the page goes on hold before it can
  // draw that (`KilnCMSWeb.AccessHold`). Text typed over the one is over the other.
  ownSave({from, to}) {
    const next = version => (version === `${from}` ? `${to}` : version)
    shown = next(shown)
    for (const entry of unsaved.values()) entry.version = next(entry.version)
  },
  // Always answered: the page takes nothing else in until it is.
  sendAgain() {
    if (away) return this.settle(true)
    const blocks = document.querySelectorAll("#in-context-blocks > [data-sort-id]")
    const order = [...blocks].map(el => el.dataset.sortId)
    this.send(this.untaken(), order.length ? {order} : {})
  },
  // Hands a new process what it lacks, until there is no more. It draws the regions
  // again, also when there is only a newer record to show.
  settle(always = false) {
    const typed = this.untaken()
    if (!always && !typed.length && shown === this.el.dataset.version) {
      away = false
      // What was saved meanwhile.
      this.updated()
      return
    }
    asked++
    this.send(typed, {rejoined: true}, taken => {
      asked--
      if (!taken) return
      shown = this.el.dataset.version
      // The text that is out already is not sent twice.
      if (!asked) this.settle()
    })
  },
  untaken() {
    for (const hook of regions) {
      if (!hook._debounce) continue
      clearTimeout(hook._debounce)
      hook._debounce = null
      note(hook)
    }
    return [...unsaved].filter(([, entry]) => !entry.taken)
  },
  // The answer names what was taken in. No list means the page is on hold, and asks
  // again.
  send(entries, more, answered = () => {}) {
    const blocks = entries.map(([id, {value, version}]) => ({id, value, version}))
    this.pushEvent("resend_blocks", {blocks, ...more}, reply => {
      if (!Array.isArray(reply?.taken)) return answered(false)
      for (const [id, entry] of entries) {
        if (reply.taken.includes(id)) mark(id, entry)
        else if (unsaved.get(id) === entry) unsaved.delete(id)
      }
      answered(true)
    })
  },
}
