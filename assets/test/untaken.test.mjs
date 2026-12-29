// What a late patch may not take off the screen (../js/untaken.js).
// Run: `npm test` in assets/.
import {beforeEach, test} from "node:test"
import assert from "node:assert/strict"

import {noteRendered} from "../js/form_unsaved.js"
import {untakenInputs} from "../js/untaken.js"

let inputs

const makeForm = (stamp = "p-0-a", attributes = {"phx-change": "validate"}) => {
  const version = {value: stamp}
  const heard = []
  return {
    isConnected: true,
    elements: [],
    heard,
    version,
    getAttribute: name => attributes[name] ?? null,
    querySelector: selector => (selector === "[name=_form_version]" && stamp ? version : null),
    dispatchEvent: event => heard.push(event.type),
  }
}

const input = (form, name, value, more = {}) => {
  const {block, attributes = {}, ...rest} = more
  const el = {
    tagName: "INPUT",
    type: "text",
    name,
    value,
    defaultValue: value,
    dataset: {},
    form,
    isConnected: true,
    block,
    getAttribute: key => attributes[key] ?? null,
    hasAttribute: key => key in attributes,
    closest: selector =>
      selector === "[data-block-id]" && el.block ? {dataset: {blockId: el.block}} : null,
    cloneNode: () => ({}),
    ...rest,
  }
  form.elements.push(el)
  return el
}

const tick = (form, name, value, checked, more = {}) =>
  input(form, name, value, {type: "checkbox", checked, defaultChecked: checked, ...more})

const list = (form, name, chosen, values) =>
  input(form, name, chosen, {
    tagName: "SELECT",
    type: "select-one",
    options: values.map(value => ({value, defaultSelected: value === chosen})),
  })

const type = (el, value) => {
  if (typeof value === "boolean") el.checked = value
  else el.value = value
  inputs.typed(el)
}

// What the server draws: noted for each input, then shown, as LiveView does.
const draw = (el, value) => {
  noteRendered(el, {...el, defaultValue: value, defaultChecked: value})
  if (typeof value === "boolean") el.checked = value
  else el.value = value
}

// One message: the patches in it, and then its events. The task ends with it.
const message = (patches, events = () => {}) => {
  inputs.patchStart()
  patches()
  events()
  return new Promise(setImmediate)
}

const push = (form, only) => {
  let answer
  inputs.pushed(form, new Promise(resolve => (answer = resolve)), only)
  return answer
}

beforeEach(() => (inputs = untakenInputs()))

test("a value the server did not take stays when the patch comes ahead of the word", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  type(title, "Typed")
  const answer = push(form)
  await message(
    () => (draw(title, "Before"), answer()),
    () => {
      inputs.undecided()
      // At once, for what reads the form when it hears the same event.
      assert.equal(title.value, "Typed")
    },
  )
  assert.equal(title.value, "Typed")
  assert.deepEqual(form.heard, ["kiln:put-back"])
})

test("and when it comes after, however often", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  type(title, "Typed")
  const answer = push(form)
  await message(answer, () => inputs.undecided())
  for (let i = 0; i < 3; i++) {
    await message(() => draw(title, "Before"))
    assert.equal(title.value, "Typed")
  }
})

test("every kind of input", async () => {
  const form = makeForm()
  const box = tick(form, "form[on]", "true", false)
  const [one, two] = ["1", "2"].map(value =>
    tick(form, "form[pick]", value, value === "1", {type: "radio"}),
  )
  const choice = list(form, "form[layout]", "a", ["a", "b"])
  const hidden = input(form, "form[note]", "Before", {type: "hidden"})
  inputs.undecided()
  type(box, true)
  one.checked = false
  type(two, true)
  type(choice, "b")
  type(hidden, "Typed")
  await message(() => {
    draw(box, false)
    draw(one, true)
    draw(two, false)
    choice.value = "a"
    draw(hidden, "Before")
  })
  assert.deepEqual(
    [box.checked, one.checked, two.checked, choice.value, hidden.value],
    [true, false, true, "b", "Typed"],
  )
})

test("a value the server took is shown as it has it", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  type(title, " Typed ")
  const answer = push(form)
  await message(() => (draw(title, "Typed"), answer()))
  assert.equal(title.value, "Typed")

  // Also by a hold that starts later.
  await message(() => {}, () => inputs.undecided())
  await message(() => draw(title, "Normalised"))
  assert.equal(title.value, "Normalised")
  assert.deepEqual(form.heard, [])
})

test("so is one taken after a hold", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  inputs.undecided()
  type(title, " Typed ")
  const answer = push(form)
  await message(() => (draw(title, "Typed"), answer()), () => inputs.decided())
  assert.equal(title.value, "Typed")
  await message(() => draw(title, "Restored"))
  assert.equal(title.value, "Restored")
})

test("what was typed since a change went out is not taken with it", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  type(title, "Ty")
  const answer = push(form)
  type(title, "Typed")
  await message(() => answer())
  await message(() => {}, () => inputs.undecided())
  await message(() => draw(title, "Ty"))
  assert.equal(title.value, "Typed")
})

test("a change that waits for its debounce is kept without a hold", async () => {
  const form = makeForm()
  const choice = list(form, "form[layout]", "a", ["a", "b"])
  type(choice, "b")
  await message(() => (choice.value = "a"))
  assert.equal(choice.value, "b")
  push(form)
  await message(() => (choice.value = "a"))
  assert.equal(choice.value, "a")
})

test("not one that goes nowhere by itself", async () => {
  const form = makeForm("p-0-a", {})
  const search = input(form, "q", "")
  type(search, "Typed")
  await message(() => (search.value = ""))
  assert.equal(search.value, "")
})

test("the change event that follows is no new change", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  const choice = list(form, "form[layout]", "a", ["a", "b"])
  for (const [el, value] of [[title, " Typed "], [choice, "b"]]) {
    type(el, value)
    const answer = push(form)
    if (el === choice) inputs.typed(el, "change")
    await message(answer)
    if (el === title) inputs.typed(el, "change")
  }
  await message(() => (draw(title, "Typed"), (choice.value = "a")))
  assert.deepEqual([title.value, choice.value], ["Typed", "a"])
})

test("one without an input event before it is", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  title.value = "Set"
  inputs.typed(title, "change")
  await message(() => draw(title, "Before"))
  assert.equal(title.value, "Set")
})

test("half a number leaves nothing to put back", async () => {
  const form = makeForm()
  const size = input(form, "form[size]", "1", {type: "number", validity: {badInput: false}})
  type(size, "12")
  size.validity.badInput = true
  type(size, "")
  await message(() => draw(size, "3"))
  assert.equal(size.value, "3")
})

test("one a hook sends is kept on hold only", async () => {
  const form = makeForm(null, {})
  const title = input(form, "value", "Before", {attributes: {"phx-hook": "InlineField"}})
  type(title, "Typed")
  await message(() => draw(title, "Before"))
  assert.equal(title.value, "Before")

  type(title, "Ty")
  const answer = push(form, title)
  type(title, "Typed")
  await message(answer)
  await message(() => draw(title, "Ty"), () => inputs.undecided())
  assert.equal(title.value, "Typed")
})

test("an input with an event of its own is answered alone", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  const note = input(form, "note", "Before", {attributes: {"phx-change": "note"}})
  type(title, "Typed")
  type(note, "Typed too")
  const answer = push(form, note)
  await message(() => answer())
  await message(() => {}, () => inputs.undecided())
  await message(() => (draw(title, "Before"), draw(note, "Taken")))
  assert.deepEqual([title.value, note.value], ["Typed", "Taken"])
})

test("a value somebody else saved another one of stays, marked as typed over the older", async () => {
  const form = makeForm("p-0-a")
  const title = input(form, "form[title]", "Before")
  type(title, "Typed")
  push(form)
  const theirs = () => {
    draw(title, "Theirs")
    form.version.value = "p-1-b"
  }
  await message(theirs, () => inputs.undecided())
  assert.equal(title.value, "Typed")
  // The server sees by the empty last part that it must not write one over the other.
  assert.equal(form.version.value, "p-1-")

  // A later patch brings the stamp again, and more is typed.
  type(title, "Typed more")
  await message(theirs)
  assert.equal(title.value, "Typed more")
  assert.equal(form.version.value, "p-1-")
})

test("also when the stamp of their save is drawn ahead of the value", async () => {
  const form = makeForm("p-0-a")
  const title = input(form, "form[title]", "Before")
  type(title, "Typed")
  push(form)
  await message(() => (form.version.value = "p-1-b"), () => inputs.undecided())
  assert.equal(form.version.value, "p-1-b")
  type(title, "Typed more")
  await message(() => draw(title, "Theirs"))
  assert.equal(title.value, "Typed more")
  assert.equal(form.version.value, "p-1-")
})

test("the person's own earlier change is nobody else's", async () => {
  const form = makeForm("p-0-a")
  const title = input(form, "form[title]", "Before")
  type(title, "Ty")
  const answer = push(form)
  type(title, "Typed")
  await message(() => (draw(title, "Ty"), answer()))
  title.value = "Typed"
  await message(() => (form.version.value = "p-1-b"), () => inputs.undecided())
  await message(() => draw(title, "Ty"))
  assert.equal(title.value, "Typed")
  assert.equal(form.version.value, "p-1-b")
})

test("nothing is typed over somebody else's save of another field", async () => {
  const form = makeForm("p-0-a")
  const title = input(form, "form[title]", "Before")
  type(title, "Typed")
  push(form)
  await message(
    () => (draw(title, "Before"), (form.version.value = "p-1-b")),
    () => inputs.undecided(),
  )
  assert.equal(title.value, "Typed")
  assert.equal(form.version.value, "p-1-b")
})

test("without a hold, somebody else's save is shown", async () => {
  const form = makeForm("p-0-a")
  const choice = input(form, "form[layout]", "a")
  type(choice, "b")
  await message(() => (draw(choice, "c"), (form.version.value = "p-1-b")))
  assert.equal(choice.value, "c")
  assert.equal(form.version.value, "p-1-b")
})

test("a block that moved keeps its text, and one that was removed gives it to no other", async () => {
  const form = makeForm()
  const first = input(form, "form[blocks][0][text]", "A", {block: "a"})
  const second = input(form, "form[blocks][1][text]", "B", {block: "b"})
  inputs.undecided()
  type(first, "Typed")
  await message(() => {
    first.name = "form[blocks][1][text]"
    second.name = "form[blocks][0][text]"
    draw(first, "A")
  })
  assert.deepEqual([first.value, second.value], ["Typed", "B"])

  first.isConnected = false
  form.elements = [second]
  second.name = "form[blocks][1][text]"
  await message(() => {})
  assert.equal(second.value, "B")
})

test("an input drawn again as a new element gets it, if it is the only one of the name", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  const item = input(form, "form[tags][]", "x")
  inputs.undecided()
  type(title, "Typed")
  type(item, "Typed item")
  const drawn = []
  await message(() => {
    title.isConnected = item.isConnected = false
    form.elements = []
    drawn.push(input(form, "form[title]", "Before"))
    drawn.push(input(form, "form[tags][]", "x"), input(form, "form[tags][]", "y"))
  })
  assert.deepEqual(drawn.map(({value}) => value), ["Typed", "x", "y"])
})

test("what a script changed since is not the person's", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  inputs.undecided()
  type(title, "Typed")
  title.value = "Set back"
  await message(() => draw(title, "Before"))
  assert.equal(title.value, "Before")
})

test("nor is one put back by another listener as the hold ends", async () => {
  const form = makeForm()
  const title = input(form, "form[title]", "Before")
  inputs.undecided()
  type(title, "Typed")
  await message(() => {}, () => {
    inputs.decided()
    title.value = "Before"
  })
  assert.equal(title.value, "Before")
})

test("a new process's page is left to what looks after a reconnect", async () => {
  const form = makeForm("p-0-a")
  const title = input(form, "form[title]", "Before")
  inputs.undecided()
  type(title, "Typed")
  inputs.left()
  // Typed while the line is down.
  type(title, "Typed more")
  await message(() => (draw(title, "Saved"), (form.version.value = "q-0-a")))
  assert.equal(title.value, "Saved")
  inputs.arrived()
  type(title, "Typed again")
  await message(() => {}, () => inputs.undecided())
  await message(() => draw(title, "Saved"))
  assert.equal(title.value, "Typed again")
})
