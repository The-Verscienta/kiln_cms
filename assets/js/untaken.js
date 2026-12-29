// What a person changed in a form and the server has not taken in yet, kept on screen
// when a late patch would take it off again.
//
// While an element waits for the answer to a push, LiveView applies patches to a copy
// of it, and brings that in with the answer. One drawn before the change, the answer to
// the focus of the field say, then puts the older value back. That is right when the
// server has the change: the same answer draws it as the server has it. It is not when
// the page is on hold (`KilnCMSWeb.PageHold`) and the change was dropped. The copy can
// come in ahead of the event that says so, in the same message, or in a later one. So
// the values are noted as a patch starts, and put back in the task that applied it:
// before anything is painted, and before anything reads the form to send it.
//
// A change counts as taken once it is answered and the page is not on hold. From then
// on the server's value is shown, whatever it made of the change.
//
// One the server never had, since it waits for its debounce, is put back in any case.
//
// Not what `phx-update="ignore"` leaves to a hook: no patch goes over that. Nor across a
// reconnect, which form_unsaved.js, form_focus.js and held_typing.js look after.

import {formStamp, generationOf, withhold} from "./form_focus.js"
import {renderedValues} from "./form_unsaved.js"

const isTick = el => el.type === "checkbox"
const isChoice = el => el.type === "radio"

const holds = el =>
  !!el?.name &&
  !!el.form &&
  ["INPUT", "TEXTAREA", "SELECT"].includes(el.tagName) &&
  !["file", "button", "submit", "reset", "image"].includes(el.type) &&
  !el.closest('[phx-update="ignore"]')

// The same input on the page a patch leaves, wherever its block has moved to: the
// number in its name is only the block's place.
function keyOf(el) {
  const block = el.closest("[data-block-id]")?.dataset.blockId ?? null
  const name = block ? el.name.replace(/\[blocks\]\[\d+\]/, "[blocks][]") : el.name
  return JSON.stringify([name, block, isTick(el) ? el.value : null])
}

// Where a value goes: the input it was typed into, or the one drawn in its place. All
// of the name for a group of radios. None when it can't be told.
function inputsFor(form, key, el) {
  if (el.isConnected && el.form === form && !isChoice(el)) return keyOf(el) === key ? [el] : []
  const found = [...form.elements].filter(other => holds(other) && keyOf(other) === key)
  return found.length > 1 && !isChoice(el) ? [] : found
}

function valueOf(inputs) {
  const [el] = inputs
  if (isTick(el)) return el.checked
  if (isChoice(el)) return inputs.find(({checked}) => checked)?.value ?? null
  if (el.type === "select-multiple")
    return [...el.options].filter(({selected}) => selected).map(({value}) => value)
  return el.value
}

function show(inputs, value) {
  const [el] = inputs
  if (isTick(el)) el.checked = value
  else if (isChoice(el)) inputs.forEach(one => (one.checked = one.value === value))
  else if (el.type === "select-multiple")
    [...el.options].forEach(option => (option.selected = value.includes(option.value)))
  // A choice that is not offered any more would leave none.
  else if (el.tagName !== "SELECT" || [...el.options].some(option => option.value === value))
    el.value = value
}

const same = (a, b) => JSON.stringify(a) === JSON.stringify(b)
const drawn = inputs => inputs.map(renderedValues)

// Whether LiveView sends a change of the input.
function sends(el) {
  const event = el.getAttribute("phx-change") || el.form.getAttribute("phx-change")
  return !!event && (!event.startsWith("[") || event.includes('"push"'))
}

// Whether a hook on the input does (`InlineField`). Which of its typing it means to send
// can't be told, so that is only put back while the page is on hold.
const hooked = el => el.hasAttribute("phx-hook") && !sends(el)

export function untakenInputs() {
  // Form -> key -> {el, value, sent, on}, a new object with every change. `on` is what
  // it was typed over, the same for every change until one is taken: the server's value
  // (`was`) in a `generation` of the form, and whether somebody else has saved another
  // value `since`.
  const forms = new Map()
  let held = false
  // The line is down, or the page is being left.
  let away = false
  // What was on screen as the first patch of this task started.
  let before = null
  // Input -> the value its last event came with, if that was an `input`.
  const heard = new WeakMap()

  const forget = ({form, key, typed}) => {
    if (forms.get(form)?.get(key) === typed) forms.get(form).delete(key)
  }

  function putBack() {
    const notes = before ?? []
    before = null
    const changed = new Set()
    for (const note of notes) {
      const {form, key, typed} = note
      if (!form.isConnected || forms.get(form)?.get(key) !== typed) continue
      if (!held && typed.sent) continue
      const inputs = inputsFor(form, key, typed.el)
      // Its block was removed.
      if (!inputs.length) {
        forget(note)
        continue
      }
      // Within a generation the server's value is this person's own. A new one is built
      // from what somebody else saved, and may have changed this very value. It can be
      // drawn later than the stamp that names the generation.
      const {on} = typed
      if (generationOf(formStamp(form)) === on.generation) on.was = drawn(inputs)
      else if (!same(drawn(inputs), on.was)) {
        if (!held) {
          forget(note)
          continue
        }
        on.since = true
      }
      if (!same(valueOf(inputs), typed.value)) {
        show(inputs, typed.value)
        changed.add(form)
      }
      // The server stops at its conflict banner then, and saves neither over the other.
      if (typed.on.since) withhold(form)
    }
    // For what goes by the values: `FormUnsaved`, `FieldConditions`.
    changed.forEach(form => form.dispatchEvent(new CustomEvent("kiln:put-back")))
  }

  return {
    typed(el, type = "input") {
      if (!holds(el)) return
      // The browser says the same again with a `change`: at once for a choice, for text
      // as the focus leaves it, which may be long after the server took it in. LiveView
      // sends nothing for that one, so nothing would tell that this is taken.
      const now = valueOf([el])
      const again = type === "change" && heard.has(el) && same(heard.get(el), now)
      if (type === "input") heard.set(el, now)
      else heard.delete(el)
      if (again || away || !(sends(el) || hooked(el))) return
      const key = keyOf(el)
      // Half a number, which is not sent either and can't be read.
      if (el.validity?.badInput) {
        forms.get(el.form)?.delete(key)
        return
      }
      if (!forms.has(el.form)) forms.set(el.form, new Map())
      const values = forms.get(el.form)
      const inputs = inputsFor(el.form, key, el)
      if (!inputs.length) return
      const generation = generationOf(formStamp(el.form))
      const on = values.get(key)?.on ?? {was: drawn(inputs), generation, since: false}
      values.set(key, {el, value: valueOf(inputs), sent: hooked(el), on})
    },
    // A change is on its way, of the whole form or of `only` one input. `answered` is
    // a promise for the server's answer, with every event in it.
    pushed(form, answered, only) {
      const notes = []
      for (const [key, typed] of forms.get(form) ?? [])
        if (!only || keyOf(only) === key) notes.push({form, key, typed})
      if (!notes.length) return
      notes.forEach(({typed}) => (typed.sent = true))
      answered.then(() => held || notes.forEach(forget))
    },
    patchStart() {
      if (before) return
      before = []
      for (const [form, values] of forms) {
        if (!form.isConnected) forms.delete(form)
        else
          for (const [key, typed] of values) {
            const inputs = inputsFor(form, key, typed.el)
            const note = {form, key, typed}
            // Not what the person left there any more.
            if (!inputs.length || !same(valueOf(inputs), typed.value)) forget(note)
            else before.push(note)
          }
      }
      // An answer that gives the page back has said so by then.
      queueMicrotask(putBack)
    },
    undecided() {
      held = true
      putBack()
    },
    decided() {
      held = false
      // Another listener may put an input back to what the server has.
      before = null
    },
    left() {
      away = true
      held = false
      before = null
      forms.clear()
    },
    arrived() {
      away = false
    },
  }
}

// Ahead of every other listener for these events: they read the inputs too.
export function watchUntaken() {
  const inputs = untakenInputs()
  for (const type of ["input", "change"])
    window.addEventListener(type, ({target}) => target instanceof Element && inputs.typed(target, type), true)

  // LiveView marks the input and then its form, with one number. An input with an event
  // of its own goes alone.
  let alone = null
  window.addEventListener("phx:push", ({target, detail}) => {
    if (detail.eventType === "hook" && target.form && hooked(target))
      inputs.pushed(target.form, detail.lockComplete, target)
    if (!["change", "submit"].includes(detail.eventType)) return
    if (target instanceof HTMLFormElement) {
      if (detail.ref !== alone) inputs.pushed(target, detail.lockComplete)
      alone = null
    } else if (target.form && target.getAttribute("phx-change")) {
      alone = detail.ref
      inputs.pushed(target.form, detail.lockComplete, target)
    }
  })

  // `kiln:dropped` is from a component, which can't say more. The page follows with one
  // of the other two (`KilnCMSWeb.PageHold.dropped/1`).
  for (const type of ["phx:kiln:undecided", "phx:kiln:dropped"])
    window.addEventListener(type, () => inputs.undecided())
  window.addEventListener("phx:kiln:decided", () => inputs.decided())
  window.addEventListener("phx:page-loading-start", ({detail}) => {
    if (["error", "redirect"].includes(detail?.kind)) inputs.left()
  })
  window.addEventListener("phx:page-loading-stop", () => inputs.arrived())
  return inputs
}
