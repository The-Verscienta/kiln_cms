// What a rich-text block does with one document change under collaboration
// (#3462). Run: `npm test` in assets/.
//
// Before #3462 every change pushed `rich_text_body`, including the ones the
// Yjs binding applied for other peers: each tab in a room sent the server a
// body per remote keystroke, and the event kept a tab nobody touched awake.
import {test} from "node:test"
import assert from "node:assert/strict"

import {isPersister, pushEventName, updateKind} from "../js/rich_text_push.js"

test("the person's own change is pushed, persister or not", () => {
  assert.equal(updateKind({remote: false, persister: true}), "local")
  assert.equal(updateKind({remote: false, persister: false}), "local")
})

test("another peer's change is mirrored only by the persister's tab", () => {
  assert.equal(updateKind({remote: true, persister: true}), "mirror")
  assert.equal(updateKind({remote: true, persister: false}), "skip")
})

test("only an explicit \"false\" makes a tab a non-persister", () => {
  assert.equal(isPersister({collabPersister: "false"}), false)
  assert.equal(isPersister({collabPersister: "true"}), true)
  // No attribute: collaboration off, or a server from before #3462. Behave as
  // every tab did then.
  assert.equal(isPersister({}), true)
})

test("a push is the person's own whenever it carries a local edit", () => {
  assert.equal(pushEventName({collab: true, pendingLocal: true}), "rich_text_body")
  // Local and remote edits share one debounce; the document goes out once and
  // carries both, so it counts as the person's.
  assert.equal(pushEventName({collab: true, pendingLocal: false}), "rich_text_mirror")
  assert.equal(pushEventName({collab: false, pendingLocal: false}), "rich_text_body")
  assert.equal(pushEventName({collab: false, pendingLocal: undefined}), "rich_text_body")
})
