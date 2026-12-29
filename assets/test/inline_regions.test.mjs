// What the page edited in place brings again of the text the server has not.
// Run: `npm test` in assets/.
import {beforeEach, test} from "node:test"
import assert from "node:assert/strict"

import {
  InlineUnsaved,
  forgetRegion,
  inlineUnsaved,
  pushRegion,
  regionTyped,
  trackRegion,
} from "../js/inline_regions.js"

let page
let bar
let heard

const region = (id, text) => {
  const hook = {
    el: {dataset: {kilnBlockId: id}},
    text,
    pushed: [],
    read: () => hook.text,
    pushEvent: (event, payload, onReply) => hook.pushed.push({event, payload, onReply}),
  }
  trackRegion(hook)
  return hook
}

beforeEach(() => {
  page = {blocks: ["a", "b"]}
  bar = {
    ...InlineUnsaved,
    el: {dataset: {state: "saved", version: "3"}},
    pushed: [],
    handleEvent: (event, fn) => (bar[event.replace("kiln:", "")] = fn),
    pushEvent: (event, payload, onReply) => bar.pushed.push({event, payload, onReply}),
  }
  heard = {}
  globalThis.window = {
    addEventListener: (type, fn) => (heard[type] = fn),
    removeEventListener: type => delete heard[type],
  }
  globalThis.document = {
    getElementById: id =>
      page.inPane
        ? null
        : id === "in-context-blocks" || page.blocks.includes(id.replace("block-wrap-", ""))
          ? {}
          : null,
    querySelectorAll: () => (page.inPane ? [] : page.blocks).map(id => ({dataset: {sortId: id}})),
  }
  bar.mounted()
})

const type = (hook, text) => {
  hook.text = text
  regionTyped(hook)
}

test("text the server dropped is sent when it asks, with the order", () => {
  const a = region("a", "Before")
  type(a, "Typed")
  pushRegion(a)
  a.pushed[0].onReply({taken: false})
  bar.undecided({send_again: false})
  assert.equal(bar.pushed.length, 0)
  bar.undecided({send_again: true})
  assert.deepEqual(bar.pushed[0].payload, {
    blocks: [{id: "a", value: "Typed", version: "3"}],
    order: ["a", "b"],
  })
  bar.pushed[0].onReply({taken: ["a"]})
  bar.undecided({send_again: true})
  assert.deepEqual(bar.pushed[1].payload.blocks, [])
  forgetRegion(a)
})

test("so is text that has not gone out yet, and text only looked at is not", () => {
  const a = region("a", "Before")
  const b = region("b", "Untouched")
  pushRegion(b)
  type(a, "Typed")
  bar.undecided({send_again: true})
  assert.deepEqual(bar.pushed[0].payload.blocks, [{id: "a", value: "Typed", version: "3"}])
  assert.equal(a.pushed.length, 0)
  forgetRegion(a)
  forgetRegion(b)
})

test("a new process gets everything that was not saved, over the version it was typed over", () => {
  const a = region("a", "Before")
  const b = region("b", "Before")
  type(a, "Taken")
  pushRegion(a)
  a.pushed[0].onReply({taken: true})
  bar.disconnected()
  type(b, "Typed offline")
  // The new page, over a newer record, takes the regions down.
  forgetRegion(a)
  forgetRegion(b)
  bar.el.dataset.version = "4"
  bar.updated()
  bar.reconnected()
  assert.deepEqual(bar.pushed[0].payload, {
    blocks: [
      {id: "a", value: "Taken", version: "3"},
      {id: "b", value: "Typed offline", version: "3"},
    ],
    rejoined: true,
  })
})

test("saved text and a removed block are forgotten, the rest keeps what it was typed over", () => {
  const [a, b, c, d] = ["a", "b", "c", "d"].map(id => region(id, "Before"))
  page.blocks = ["a", "b", "d"]
  for (const hook of [a, b, c]) {
    type(hook, "Typed")
    pushRegion(hook)
  }
  a.pushed[0].onReply({taken: true})
  bar.el.dataset.version = "4"
  bar.updated()
  // Taken in by a process that has version 4: over that one from here on.
  type(d, "Typed later")
  pushRegion(d)
  bar.el.dataset = {state: "saving", version: "5"}
  d.pushed[0].onReply({taken: true})
  bar.updated()
  bar.disconnected()
  bar.reconnected()
  assert.deepEqual(bar.pushed[0].payload.blocks, [
    {id: "b", value: "Typed", version: "3"},
    {id: "d", value: "Typed later", version: "5"},
  ])
  for (const hook of [a, b, c, d]) forgetRegion(hook)
})

// The line drops, and the page of a new process is over `version`.
const reconnect = version => {
  bar.disconnected()
  bar.el.dataset.version = version
  bar.updated()
  bar.reconnected()
}

test("text that was refused is never sent again, and new text over what is shown is", () => {
  const a = region("a", "Before")
  const b = region("b", "Before")
  type(a, "Typed over 3")
  bar.el.dataset.state = "unsaved"
  type(b, "Typed too")
  reconnect("4")
  // One has a place, the other was typed over a record saved over since.
  bar.pushed[0].onReply({taken: ["b"]})
  assert.equal(bar.pushed.length, 1)
  forgetRegion(a)
  bar.updated()
  reconnect("4")
  assert.deepEqual(bar.pushed[1].payload.blocks, [{id: "b", value: "Typed too", version: "4"}])
  bar.pushed[1].onReply({taken: ["b"]})

  const redrawn = region("a", "Theirs")
  type(redrawn, "Over 4")
  pushRegion(redrawn)
  reconnect("4")
  assert.deepEqual(bar.pushed[2].payload.blocks[1], {id: "a", value: "Over 4", version: "4"})
  for (const hook of [b, redrawn]) forgetRegion(hook)
})

test("a lost answer changes nothing about what the text was typed over", () => {
  const a = region("a", "Before")
  type(a, "Typed")
  reconnect("4")
  reconnect("5")
  assert.deepEqual(bar.pushed[1].payload.blocks, [{id: "a", value: "Typed", version: "3"}])
  forgetRegion(a)
})

test("a new process gets nothing else before it has judged what it was sent", () => {
  const a = region("a", "Before")
  type(a, "Typed")
  reconnect("4")
  // Still over the text of version 3.
  type(a, "Typed more")
  pushRegion(a)
  assert.equal(a.pushed.length, 0)
  bar.updated()
  // On hold: it asks again, and needs to hear that this comes from before it.
  bar.pushed[0].onReply({taken: false})
  bar.undecided({send_again: true})
  const {blocks, rejoined} = bar.pushed[1].payload
  assert.deepEqual([blocks, rejoined], [[{id: "a", value: "Typed more", version: "3"}], true])

  type(a, "And more")
  // The region is drawn again, then the answer.
  forgetRegion(a)
  bar.pushed[1].onReply({taken: []})
  assert.deepEqual(bar.pushed[2].payload.blocks, [{id: "a", value: "And more", version: "3"}])
  bar.pushed[2].onReply({taken: []})
  assert.equal(bar.pushed.length, 3)
  const redrawn = region("a", "Theirs")
  type(redrawn, "Typed")
  pushRegion(redrawn)
  assert.equal(redrawn.pushed.length, 1)
  forgetRegion(redrawn)
})

// Heard before LiveView sends the save.
const save = type =>
  heard[type]({type, target: {closest: selector => (selector === `[phx-${type}=save]` ? {} : null)}})

test("a save goes out behind the text noted since the reconnect, and does not wait", () => {
  for (const event of ["click", "submit"]) {
    bar.pushed = []
    bar.el.dataset = {state: "unsaved", version: "3"}
    bar.mounted()
    const [a, b] = ["a", "b"].map(id => region(id, "Before"))
    type(a, "Typed offline")
    reconnect("3")
    save(event)
    type(b, "Typed since")
    heard[event]({type: event, target: {closest: () => null}})
    assert.equal(bar.pushed.length, 2)
    save(event)
    const sent = {id: "b", value: "Typed since", version: "3"}
    assert.deepEqual(bar.pushed[2].payload.blocks.at(-1), sent)
    assert.equal(bar.pushed[2].payload.rejoined, true)

    // Answered in turn, then the save. None of it goes out again after that.
    bar.pushed[0].onReply({taken: ["a"]})
    bar.pushed[1].onReply({taken: ["a"]})
    assert.equal(bar.pushed.length, 3)
    bar.pushed[2].onReply({taken: ["a", "b"]})
    bar.el.dataset = {state: "saved", version: "4"}
    bar.updated()
    save(event)
    reconnect("4")
    assert.equal(bar.pushed.length, 3)
    for (const hook of [a, b]) forgetRegion(hook)
  }
  bar.destroyed()
  assert.deepEqual(heard, {})
})

test("a save while the line is down sends nothing, and no answer leaves none waiting", () => {
  const a = region("a", "Before")
  type(a, "Typed")
  bar.disconnected()
  save("click")
  assert.equal(bar.pushed.length, 0)
  bar.reconnected()
  save("click")
  bar.disconnected()
  save("click")
  bar.reconnected()
  assert.deepEqual(bar.pushed.map(({payload}) => payload.blocks[0].version), ["3", "3", "3"])
  bar.pushed[2].onReply({taken: ["a"]})
  assert.equal(bar.pushed.length, 3)
  forgetRegion(a)
})

test("a newer record is asked for even with nothing to send", () => {
  reconnect("4")
  assert.deepEqual(bar.pushed[0].payload, {blocks: [], rejoined: true})
  bar.pushed[0].onReply({taken: []})
  assert.equal(bar.pushed.length, 1)
})

test("beside a preview, a closed text is kept, and a field of the document goes with them", () => {
  page.inPane = true
  const a = region("a", "Before")
  type(a, "Typed")
  pushRegion(a)
  a.pushed[0].onReply({taken: true})
  forgetRegion(a)
  const title = region("title", "Before")
  title.push = value => ["update_scalar", {field: "title", value}]
  type(title, "Typed title")
  pushRegion(title)
  assert.equal(title.pushed[0].event, "update_scalar")
  assert.deepEqual(title.pushed[0].payload, {field: "title", value: "Typed title"})
  title.pushed[0].onReply({taken: false})
  bar.el.dataset.state = "unsaved"
  bar.updated()

  bar.undecided({send_again: true})
  const sent = {id: "title", value: "Typed title", version: "3"}
  assert.deepEqual(bar.pushed[0].payload, {blocks: [sent]})
  bar.disconnected()
  bar.reconnected()
  assert.deepEqual(bar.pushed[1].payload, {
    blocks: [{id: "a", value: "Typed", version: "3"}, sent],
    rejoined: true,
  })
  forgetRegion(title)
})

test("nothing is sent after a reconnect with nothing unsaved", () => {
  bar.disconnected()
  bar.reconnected()
  assert.equal(bar.pushed.length, 0)
})

test("text typed over a version the page then saved itself is over the saved one", () => {
  const a = region("a", "Before")
  type(a, "Typed")
  pushRegion(a)
  a.pushed[0].onReply({taken: true})
  bar.stored({from: 3, to: 4})
  const b = region("b", "Before")
  type(b, "Typed too")
  pushRegion(b)
  b.pushed[0].onReply({taken: false})
  // Not a version nothing was typed over.
  bar.stored({from: 7, to: 8})

  reconnect("4")
  assert.deepEqual(
    bar.pushed[0].payload.blocks.map(({id, version}) => [id, version]),
    [["a", "4"], ["b", "4"]],
  )
  forgetRegion(a)
  forgetRegion(b)
})

test("says whether something is unsaved, from the first keystroke until it is saved", () => {
  const a = region("a", "Before")
  assert.equal(inlineUnsaved(), false)
  type(a, "Typed")
  assert.equal(inlineUnsaved(), true)
  pushRegion(a)
  a.pushed[0].onReply({taken: true})
  assert.equal(inlineUnsaved(), true)
  bar.updated()
  assert.equal(inlineUnsaved(), false)
  forgetRegion(a)
})
