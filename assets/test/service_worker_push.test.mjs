// Runs the real priv/static/sw.js and checks what its push handler shows
// (#628, #3825).
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"
import {test} from "node:test"
import vm from "node:vm"

const source = readFileSync(new URL("../../priv/static/sw.js", import.meta.url), "utf8")

async function show(payload) {
  const handlers = {}
  const shown = []
  const self = {
    addEventListener: (type, handler) => (handlers[type] = handler),
    registration: {
      showNotification: (title, options) => {
        shown.push({title, ...options})
        return Promise.resolve()
      }
    },
    location: {origin: "https://cms.example.com"}
  }
  vm.runInNewContext(source, {self, URL, Promise, console})

  const waits = []
  handlers.push({
    data: payload && {json: () => JSON.parse(JSON.stringify(payload))},
    waitUntil: (promise) => waits.push(promise)
  })
  await Promise.all(waits)

  assert.equal(shown.length, 1)
  return shown[0]
}

test("a minimal push alerts again when it replaces the last one", async () => {
  const shown = await show({
    title: "New notification",
    body: "Open Kiln to see it.",
    tag: "kiln",
    renotify: true,
    url: "/editor/inbox"
  })

  assert.equal(shown.renotify, true)
  // `showNotification` throws on `renotify` without a tag.
  assert.equal(shown.tag, "kiln")
  assert.equal(shown.data.url, "/editor/inbox")
  assert.equal(shown.icon, "/images/app-icon-192.png")
})

test("a full push still replaces the same kind quietly", async () => {
  const shown = await show({title: "Review requested", tag: "kiln-review", url: "/editor"})
  assert.equal(shown.renotify, false)
  assert.equal(shown.tag, "kiln-review")
})

test("a push with no data still shows a notification", async () => {
  const shown = await show(null)
  assert.equal(shown.title, "KilnCMS")
  assert.equal(shown.renotify, false)
})
