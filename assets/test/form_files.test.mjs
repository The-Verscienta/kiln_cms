// The size check of file fields on public forms (#2263): what each file
// input is told when one file, or all of them together, is over the limit.
// The server checks every size itself; this only spares the upload.
// Run: `npm test` in assets/.
import {test} from "node:test"
import assert from "node:assert/strict"

import {sizeMessage} from "../js/form_files.js"

const limits = {max: 5, maxTotal: 8, tooLarge: "too large", totalTooLarge: "too large together"}

test("a file within both limits says nothing, at the limit too", () => {
  assert.equal(sizeMessage(0, 0, limits), "")
  assert.equal(sizeMessage(5, 5, limits), "")
  assert.equal(sizeMessage(4, 8, limits), "")
})

test("a file over the per-file limit says so, whatever the total", () => {
  assert.equal(sizeMessage(6, 6, limits), "too large")
  assert.equal(sizeMessage(6, 20, limits), "too large")
})

test("files over the total together: each input that holds one says so", () => {
  assert.equal(sizeMessage(4, 9, limits), "too large together")
  assert.equal(sizeMessage(5, 9, limits), "too large together")
})

test("an empty input never carries the total's message", () => {
  assert.equal(sizeMessage(0, 9, limits), "")
})

test("a missing message is no message, never undefined", () => {
  assert.equal(sizeMessage(6, 6, {max: 5, maxTotal: 8}), "")
  assert.equal(sizeMessage(4, 9, {max: 5, maxTotal: 8}), "")
})
