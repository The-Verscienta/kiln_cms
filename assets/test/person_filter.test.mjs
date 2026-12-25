// The content list's person picker (#3937): what each key does, how the
// highlight moves, and the two things the hook does to the input (its text
// after the server replaced it, and its validity). Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {PersonFilter, nextActive, pickerKey} from "../js/person_filter.js"

const state = (over = {}) => ({open: true, active: true, composing: false, ...over})

test("Down and Up move while the list is open; Down opens a closed list", () => {
  assert.equal(pickerKey("ArrowDown", state()), "next")
  assert.equal(pickerKey("ArrowUp", state()), "prev")
  assert.equal(pickerKey("ArrowDown", state({open: false})), "open")
  assert.equal(pickerKey("ArrowUp", state({open: false})), null)
})

test("Enter picks the highlighted option and never submits while the list is open", () => {
  assert.equal(pickerKey("Enter", state()), "pick")
  assert.equal(pickerKey("Enter", state({active: false})), "block")
})

test("Enter on a closed list is left to the form", () => {
  assert.equal(pickerKey("Enter", state({open: false})), null)
})

test("Enter that ends a composition does nothing here", () => {
  assert.equal(pickerKey("Enter", state({composing: true})), null)
})

test("Escape and Tab close an open list, and are untouched on a closed one", () => {
  assert.equal(pickerKey("Escape", state()), "close")
  assert.equal(pickerKey("Tab", state()), "close-through")
  assert.equal(pickerKey("Escape", state({open: false})), null)
  assert.equal(pickerKey("Tab", state({open: false})), null)
  assert.equal(pickerKey("a", state()), null)
})

test("the highlight wraps, and Up from nothing lands on the last option", () => {
  assert.equal(nextActive(-1, 1, 3), 0)
  assert.equal(nextActive(2, 1, 3), 0)
  assert.equal(nextActive(0, -1, 3), 2)
  assert.equal(nextActive(-1, -1, 3), 2)
  assert.equal(nextActive(-1, 1, 0), -1)
})

// A picker root with one search input and one hidden value input.
const fakePicker = ({sync = "0", query = "", picked = "", value = "", typed = ""} = {}) => {
  const input = {
    value: typed,
    validity: "",
    attributes: {},
    setCustomValidity(message) { this.validity = message },
    setAttribute(name, v) { this.attributes[name] = v },
    removeAttribute(name) { delete this.attributes[name] },
    getAttribute(name) { return this.attributes[name] ?? null },
  }
  const hidden = {value}
  const el = {
    dataset: {sync, query, picked, invalidMessage: "Pick a person from the list"},
    querySelector(selector) {
      if (selector === "[data-person-search]") return input
      if (selector === "input[type=hidden]") return hidden
      return null
    },
    querySelectorAll() { return [] },
  }
  const hook = {...PersonFilter, el, active: -1, sync}
  return {hook, input, hidden, el}
}

test("typed text that is not a pick is invalid, with the picker's own message", () => {
  const {hook, input} = fakePicker({typed: "al"})
  hook.validate()
  assert.equal(input.validity, "Pick a person from the list")
})

test("an empty input is invalid too", () => {
  const {hook, input} = fakePicker()
  hook.validate()
  assert.equal(input.validity, "Pick a person from the list")
})

test("the pick's own label over its id is valid", () => {
  const {hook, input} = fakePicker({typed: "Alex Kim", picked: "Alex Kim", value: "id-1"})
  hook.validate()
  assert.equal(input.validity, "")
})

test("text edited after a pick is invalid before the server hears of it", () => {
  const {hook, input} = fakePicker({typed: "Alex Ki", picked: "Alex Kim", value: "id-1"})
  hook.validate()
  assert.equal(input.validity, "Pick a person from the list")
})

test("a patch writes the server's text in only when sync changed", () => {
  const {hook, input, el, hidden} = fakePicker({typed: "al"})

  el.dataset.query = "ignored"
  hook.updated()
  assert.equal(input.value, "al")

  el.dataset.sync = "1"
  el.dataset.query = "Alex Kim"
  el.dataset.picked = "Alex Kim"
  hidden.value = "id-1"
  hook.updated()
  assert.equal(input.value, "Alex Kim")
  assert.equal(input.validity, "")
})

test("taking an option writes its label into the input at once", () => {
  const {hook, input} = fakePicker({typed: "al"})
  hook.take({dataset: {label: "Alex Kim"}})
  assert.equal(input.value, "Alex Kim")
})
