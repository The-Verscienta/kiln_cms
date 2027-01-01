// What is typed into the console's forms while the page is on hold and takes
// nothing in (`KilnCMSWeb.PageHold`). LiveView sends a form's change once, so one
// that was dropped would stay on screen looking like the rest until a patch took
// it away, or a save left it out. This keeps it from `kiln:undecided`, and sends it
// again on `kiln:decided`, or to the process that took over if the page had to be
// opened afresh. What finds no place there is said to be lost.
//
// A change that is written at once is not sent again: somebody else may have made
// another one since, and the server may have written this one already. Its input
// goes back to what the server has, and that is said too. `data-writes-at-once` marks
// those, beside the `phx-change` of a form or of an input with an event of its own.
//
// A page whose live connection was refused after it was joined (./live_refusal.js)
// comes back through LiveView's own recovery, which has nowhere to put the text of a
// form that only a click had opened. That is said to be lost as well.
//
// Not for the content editor's form (`form_unsaved.js`) nor the text edited in
// place (`inline_regions.js`), which the server asks for itself.

import {renderedValues, valuesNow} from "./form_unsaved.js"

// The change that made the server look at the session was itself dropped, and it
// may have waited for its debounce. Sending again what was taken is harmless.
const RECENT_MS = 10_000

// What has the change event: the input itself, or else its form.
const sender = el => (el.getAttribute("phx-change") ? el : el.form)

const writesAtOnce = el => sender(el).hasAttribute("data-writes-at-once")

// LiveView's own word for a form whose typing is not for a new process.
const staysHere = el => el.form.getAttribute("phx-auto-recover") === "ignore"

const kept = el =>
  !!el?.name &&
  !!el.form &&
  el.type !== "file" &&
  !!sender(el).getAttribute("phx-change") &&
  (writesAtOnce(el) || !el.form.querySelector("#form-unsaved"))

export const isTick = el => el.type === "checkbox" || el.type === "radio"

export function valueOf(el) {
  if (isTick(el)) return el.checked
  if (el.type === "select-multiple") return [...el.options].map(option => option.selected)
  return el.value
}

export function show(el, value) {
  if (isTick(el)) el.checked = value
  else if (el.type === "select-multiple")
    [...el.options].forEach((option, i) => (option.selected = !!value[i]))
  else if (el.value !== value) el.value = value
}

// What is chosen or typed, and what the server drew there: of the whole group for a
// radio, whose own state doesn't say what another choice was changed from.
const group = el =>
  el.type === "radio"
    ? [...el.form.elements].filter(other => other.type === "radio" && other.name === el.name)
    : [el]
export const has = el => JSON.stringify(group(el).flatMap(valuesNow))
export const drawn = el => JSON.stringify(group(el).flatMap(renderedValues))

// Back to what the server has, with the others of its name for a tick.
export function showServers(el) {
  const names = isTick(el) ? [...el.form.elements].filter(({name}) => name === el.name) : [el]
  for (const one of names) {
    const values = renderedValues(one)
    if (isTick(one)) one.checked = values.length > 0
    else if (one.tagName === "SELECT")
      [...one.options].forEach(option => (option.selected = values.includes(option.value)))
    else one.value = values[0] ?? ""
  }
}

// The input as it is on the page now, which a new process may have drawn again.
function onPage(el, {id, form}) {
  if (el.isConnected) return el
  if (id) {
    const now = document.getElementById(id)
    return now?.name === el.name ? now : null
  }
  const inputs = (form && document.getElementById(form)?.elements) || []
  const same = now => now.name === el.name && (!isTick(el) || now.value === el.value)
  return [...inputs].find(same) ?? null
}

// Last, so that an input whose change the server answers by changing another comes
// in the order they were made. Of a group of radios only the last one chosen counts.
function put(map, el, value) {
  for (const other of map.keys())
    if (
      other === el ||
      (el.type === "radio" && other.type === "radio" && other.name === el.name && other.form === el.form)
    )
      map.delete(other)
  map.set(el, value)
}

// The form's own change event, for this one input and without its debounce. Marked,
// so that it counts as no use of the session (`IdleSession.resent?/1`).
export function changeCommand(el) {
  const own = el.getAttribute("phx-change")
  const event = own || el.form.getAttribute("phx-change")
  const target = own ? null : el.form.getAttribute("phx-target")
  const commands = event.startsWith("[") ? JSON.parse(event) : [["push", {event}]]

  return JSON.stringify(
    commands.map(([name, args]) =>
      name === "push"
        ? [
            name,
            {
              ...args,
              ...(target && !args.target ? {target} : {}),
              value: {...args.value, _resent: "true"},
            },
          ]
        : [name, args],
    ),
  )
}

// Whether LiveView sends it to a new process, given that its form is there.
const recovered = el =>
  !!el.form.id &&
  !!el.form.getAttribute("phx-change") &&
  !el.getAttribute("phx-change") &&
  !staysHere(el)

export function heldTyping({push, lost, now = () => Date.now(), joined = () => true}) {
  // Input -> when it was last typed into.
  const recent = new Map()
  // Input -> what was in it, while the page is on hold.
  let held = null
  // Whether the process holds text that a new one would not get back: on a tab that
  // is not shown, or on a later page of a list.
  let drafts = false
  // Inputs typed into since the page was opened, saved or not.
  const touched = new Set()
  // Inputs whose change is written at once, typed into with nobody to send it to.
  const unsent = new Set()
  // Input -> what was in it, while the page's connection is refused.
  let refusal = null
  // `drafts` as the refusal found it.
  let refusedDrafts = false
  // Whether the hold began before the page was ever joined.
  let early = false
  // Inputs put back to what the server has, until they are typed into again.
  const putBack = new WeakSet()

  const keep = (el, map = held) =>
    put(map, el, {
      value: valueOf(el),
      values: writesAtOnce(el) && valuesNow(el),
      id: el.id,
      form: el.form.id,
      now: has(el),
      base: drawn(el),
    })

  // Whether a page that was never joined may have it back: not over what somebody
  // else has changed since, nor where the choice is gone.
  const fits = ({el, value, now, base}) => {
    if (![base, now].includes(drawn(el))) return false
    show(el, value)
    return has(el) === now
  }

  // Whether what a refused page held has no place on the one that came back. An
  // input of the same id and name in another form is not its place. What LiveView
  // doesn't send again is judged by what the server drew: an input in use keeps
  // its text on the screen. A choice to be written at once goes back to the server's,
  // so that leaving the input can't send it later, over somebody else's.
  const homeless = ([el, note]) => {
    const now = onPage(el, note)
    if (now?.form?.id !== note.form) return true
    if (recovered(now) || drawn(now) === note.now) return false
    if (writesAtOnce(now)) {
      showServers(now)
      putBack.add(now)
    }
    return true
  }

  const giveBack = (rejoined, gone = false) => {
    if (!held) return gone && lost()
    const all = [...held].map(([el, note]) => ({el: onPage(el, note), ...note}))
    held = null
    if (!rejoined) early = false
    let missing = gone || (rejoined && drafts)
    const again = []
    for (const note of all) {
      const {el, values} = note
      if (!el || (rejoined && staysHere(el) && !writesAtOnce(el))) missing = true
      else if (!writesAtOnce(el)) {
        if (!early || fits(note)) again.push(note)
        else {
          showServers(el)
          missing = true
        }
      }
      // The same means it was taken in before the hold.
      else if (`${values}` !== `${renderedValues(el)}`) {
        showServers(el)
        putBack.add(el)
        missing = true
      }
    }
    early = false
    if (missing) lost()
    // All of them first: the answer to one draws the whole form.
    again.forEach(({el, value}) => show(el, value))
    again.forEach(({el}) => {
      // The page may be put on hold again before this is taken in.
      put(recent, el, now())
      push(el)
    })
  }

  return {
    // Whether the page may hear of it: LiveView would send a change that is written
    // at once when its debounce ends, which can be after the hold.
    typed(el) {
      if (!kept(el)) return true
      put(recent, el, now())
      if (!writesAtOnce(el)) touched.add(el)
      else if (!joined()) unsent.add(el)
      if (refusal && el.type !== "search") keep(el, refusal)
      putBack.delete(el)
      if (!held) return true
      keep(el)
      return !writesAtOnce(el)
    },
    // The same for one that waited for the input to be left.
    blurred: el => !putBack.has(el) && !(held?.has(el) && writesAtOnce(el)),
    // `all`: nothing went out yet, since the page was never joined (./live_refusal.js).
    undecided({all = false} = {}) {
      drafts = !!document.querySelector("[data-drafts=true]")
      if (held) return
      held = new Map()
      early = all
      for (const [el, at] of recent) {
        // One still being typed into may not have gone out at all.
        const open = all || now() - at < RECENT_MS || el === document.activeElement
        if (el.isConnected && open) keep(el)
        else recent.delete(el)
      }
    },
    // The connection of a joined page is refused, and may be let in later.
    refused() {
      if (refusal) return
      refusal = new Map()
      refusedDrafts = !!document.querySelector("[data-drafts=true]")
      for (const el of [...touched, ...unsent])
        if (el.isConnected && el.type !== "search") keep(el, refusal)
    },
    decided: () => giveBack(false),
    rejoined() {
      // What was kept for a hold as well is given back, or said to be lost, there.
      // Each of them is looked at, since some are put back.
      const lacking = [...(refusal ?? [])].filter(note => !held?.has(note[0]) && homeless(note))
      const gone = lacking.length > 0 || (!!refusal && refusedDrafts)
      refusal = null
      unsent.clear()
      giveBack(true, gone)
    },
    lost,
    // Whether a page loaded again might lack something typed into this one.
    // `refused`: for a page whose connection is refused. What is typed to search with
    // doesn't count then, and what was to be written at once and never went out does.
    typedInto: ({refused = false} = {}) =>
      [...touched, ...(refused ? unsent : [])].some(
        el => el.isConnected && !(refused && el.type === "search"),
      ),
    left() {
      held = null
      refusal = null
      unsent.clear()
      touched.clear()
      recent.clear()
    },
  }
}

export function watchHeldTyping(liveSocket) {
  const typing = heldTyping({
    push: el => liveSocket.execJS(el, changeCommand(el), "change"),
    // Answered by `KilnCMSWeb.TypingFeedback`.
    lost: () => {
      const main = document.querySelector("[data-phx-main]")
      if (main) liveSocket.execJS(main, JSON.stringify([["push", {event: "typing_lost"}]]))
    },
    joined: () => liveSocket.main?.channel.state === "joined",
  })

  const listen = (types, heard) => {
    for (const type of types)
      window.addEventListener(
        type,
        event => {
          if (event.target instanceof Element && !heard(event.target)) event.stopImmediatePropagation()
        },
        true,
      )
  }
  listen(["input", "change"], typing.typed)
  listen(["blur"], typing.blurred)
  // From a component (`KilnCMSWeb.PageHold.dropped/1`).
  window.addEventListener("phx:kiln:dropped", () => typing.undecided())
  window.addEventListener("phx:kiln:undecided", () => typing.undecided())
  window.addEventListener("phx:kiln:decided", () => typing.decided())
  window.addEventListener("phx:page-loading-start", ({detail}) => {
    if (detail?.kind === "redirect") typing.left()
  })
  window.addEventListener("phx:page-loading-stop", ({detail}) => {
    if (detail?.kind === "initial") typing.rejoined()
  })
  return typing
}
