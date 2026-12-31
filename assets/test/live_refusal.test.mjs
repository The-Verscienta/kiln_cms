// What a page does when the admin allowlist refuses its live connection (#4093).
// Run: `npm test` in assets/.
//
// Phoenix's own socket and channel, on a WebSocket and a clock made up here. The
// view stands in for LiveView's, as far as the last test pins it.
import {test} from "node:test"
import {noteRendered} from "../js/form_unsaved.js"
import assert from "node:assert/strict"
import {readFileSync} from "node:fs"

globalThis.window = {addEventListener: () => {}}
const {Socket} = await import("../../deps/phoenix/priv/static/phoenix.mjs")
const {keepUnsavedLine} = await import("../js/kept_line.js")
const {holdPage} = await import("../js/leaving.js")
const {GIVE_UP_MS, RELOAD_MEMORY_MS} = await import("../js/collab_refusal.js")
const {causeOf, REFUSED_PAGE, watchTyping, watchRefusals} = await import("../js/live_refusal.js")

const UNLISTED = {redirect: {to: REFUSED_PAGE}}
const STALE = {redirect: {to: `${REFUSED_PAGE}?reason=stale`}}
const UNAVAILABLE = {redirect: {to: `${REFUSED_PAGE}?reason=unavailable`}}

function fakeStorage() {
  const kept = new Map()
  return {
    getItem: key => (kept.has(key) ? kept.get(key) : null),
    setItem: (key, value) => kept.set(key, String(value)),
  }
}

// One page load. `answer` is what every join gets: null for "ok". `went` lists
// where the page was sent, in order.
function page(t, {answer = UNLISTED, unsaved = false, storage = fakeStorage(), inPage = true, hasNotice = true, hangsUp = false} = {}) {
  if (!page.ticking) t.mock.timers.enable({apis: ["setTimeout", "setInterval", "Date"], now: 1_000_000})
  t.mock.method(Math, "random", () => 0.5)
  holdPage(false)
  const state = {hangsUp, answer, unsaved, asked: [], went: [], notices: [], held: [], frozen: false, stopped: 0, other: []}
  const listeners = {}

  class Line {
    constructor() {
      state.asked.push(Date.now())
      this.readyState = 0
      this.bufferedAmount = 0
      setTimeout(() => {
        if (this.readyState !== 0) return
        this.readyState = 1
        this.onopen({})
      }, 20)
    }
    send(frame) {
      const [joinRef, ref, topic, event] = JSON.parse(frame)
      if (event === "phx_join" && state.hangsUp) return this.close(1000)
      const refused = event === "phx_join" && state.answer
      const payload = refused
        ? {status: "error", response: state.answer}
        : {status: "ok", response: {}}
      const data = JSON.stringify([joinRef, ref, topic, "phx_reply", payload])
      setTimeout(() => this.readyState === 1 && this.onmessage({data}), 10)
    }
    close(code = 1000) {
      if (this.readyState > 1) return
      this.readyState = 3
      setTimeout(() => this.onclose({code}), 10)
    }
  }

  const socket = new Socket("ws://x/live", {transport: Line})
  const liveSocket = {
    socket,
    main: null,
    connect: () => socket.connect(),
    disconnect: done => socket.disconnect(done),
    newRootView() {
      const channel = socket.channel("lv:main")
      return {el: {isConnected: inPage}, channel, onJoinError: response => state.other.push(response)}
    },
  }
  const win = {
    addEventListener: (name, fn) => (listeners[name] = fn),
    removeEventListener: (name, fn) => listeners[name] === fn && delete listeners[name],
    stop: () => (state.stopped += 1),
    location: {
      reload: () => state.went.push("reload"),
      replace: to => state.went.push(to),
      assign: to => state.went.push(`by button: ${to}`),
    },
  }
  const {leave} = watchRefusals(liveSocket, {
    hasUnsaved: () => state.unsaved,
    storage,
    notify: cause => {
      state.notices.push(cause)
      return hasNotice
    },
    hold: on => {
      state.held.push(on)
      holdPage(on)
    },
    freeze: on => (state.frozen = on),
    win,
  })
  keepUnsavedLine(liveSocket, () => state.unsaved)
  const view = (liveSocket.main = liveSocket.newRootView())
  view.channel.join().receive("error", response => view.onJoinError(response))
  liveSocket.connect()

  state.leave = leave
  state.storage = storage
  state.joined = () => view.channel.state === "joined"
  state.asks = () => {
    const event = {prevented: false, preventDefault: () => (event.prevented = true)}
    listeners.beforeunload?.(event)
    return event.prevented
  }
  state.wait = ms => {
    for (let i = 0; i < ms; i += 10) t.mock.timers.tick(10)
  }
  state.wait(100)
  return state
}

test("the cause is read off the server's redirect, and nothing else counts", () => {
  assert.equal(causeOf(UNLISTED), "unlisted")
  assert.equal(causeOf(STALE), "stale")
  assert.equal(causeOf(UNAVAILABLE), "unavailable")
  assert.equal(causeOf({redirect: {to: `${REFUSED_PAGE}?reason=else`}}), "unlisted")
  assert.equal(causeOf({redirect: {to: "/sign-in"}}), null)
  assert.equal(causeOf({redirect: {to: `${REFUSED_PAGE}/more`}}), null)
  assert.equal(causeOf({reason: "reload", status: 403, token: "t"}), null)
  assert.equal(causeOf({live_redirect: {to: REFUSED_PAGE}}), null)
  assert.equal(causeOf(undefined), null)
})

test("with nothing unsaved the page settles once, takes no typing and asks for no more", t => {
  const state = page(t)
  state.wait(30_000)
  assert.deepEqual(state.went, [REFUSED_PAGE])
  assert.equal(state.asked.length, 1)
  assert.equal(state.frozen, true)
  assert.deepEqual(state.notices, [])
  assert.equal(state.asks(), false)
})

test("any other refused join is LiveView's", t => {
  const blocked = {reason: "reload", status: 403, token: "t"}
  const state = page(t, {answer: blocked, unsaved: true})
  assert.deepEqual(state.other, [blocked])
  assert.deepEqual(state.went, [])
  assert.deepEqual(state.held, [])
})

test("unsaved text holds the page, which connects anew after waits that grow", t => {
  const state = page(t, {unsaved: true})
  assert.deepEqual(state.notices, ["unlisted"])
  assert.deepEqual(state.held, [true])
  assert.equal(state.frozen, false)
  state.wait(180_000)
  assert.deepEqual(state.went, [])
  assert.deepEqual(state.held, [true])
  const gaps = state.asked.slice(1).map((at, i) => at - state.asked[i])
  assert.ok(gaps[0] <= 1500, `${gaps}`)
  for (let i = 1; i < 5; i++) assert.ok(gaps[i] > gaps[i - 1] * 1.5, `${gaps}`)
  assert.ok(Math.max(...gaps) <= 30_500, `${gaps}`)
  assert.ok(gaps.length <= 13, `${gaps.length} attempts in three minutes`)
})

test("an admitted attempt joins the same view again and ends the hold", t => {
  const state = page(t, {unsaved: true})
  state.wait(5000)
  state.answer = null
  state.wait(31_000)
  assert.equal(state.joined(), true)
  assert.deepEqual(state.held, [true, false])
  assert.equal(state.notices.at(-1), null)
  assert.equal(state.asks(), false)
  assert.deepEqual(state.went, [])
  assert.deepEqual(state.other, [])
  const attempts = state.asked.length
  state.wait(60_000)
  assert.equal(state.asked.length, attempts)
})

test("text that is gone by the next refusal lets the page settle", t => {
  const state = page(t, {unsaved: true})
  state.unsaved = false
  state.wait(5000)
  assert.deepEqual(state.went, [REFUSED_PAGE])
  assert.equal(state.notices.at(-1), null)
})

test("a held page asks before it unloads, for as long as it holds something", t => {
  const state = page(t, {unsaved: true})
  assert.equal(state.asks(), true)
  state.leave()
  assert.deepEqual(state.went, [`by button: ${REFUSED_PAGE}`])
  // Whoever stays is not asked again, and the page goes on trying.
  const attempts = state.asked.length
  state.wait(60_000)
  assert.equal(state.went.length, 1)
  assert.ok(state.asked.length > attempts)
  state.unsaved = false
  assert.equal(state.asks(), false)
})

test("the notice follows the cause of the last refusal", t => {
  const state = page(t, {unsaved: true, answer: UNAVAILABLE})
  assert.deepEqual(state.notices, ["unavailable"])
  state.answer = UNLISTED
  state.wait(5000)
  assert.equal(state.notices.at(-1), "unlisted")
})

test("a stale page loads again once, then settles", t => {
  const first = page(t, {answer: STALE})
  assert.deepEqual(first.went, ["reload"])
  page.ticking = true
  try {
    const second = page(t, {answer: STALE, storage: first.storage})
    assert.deepEqual(second.went, [`${REFUSED_PAGE}?reason=stale`])
    t.mock.timers.setTime(Date.now() + RELOAD_MEMORY_MS)
    const later = page(t, {answer: STALE, storage: first.storage})
    assert.deepEqual(later.went, ["reload"])
  } finally {
    page.ticking = false
  }
})

test("where the browser keeps nothing, a stale page settles at once", t => {
  assert.deepEqual(page(t, {answer: STALE, storage: null}).went, [`${REFUSED_PAGE}?reason=stale`])
})

test("where the browser refuses to keep the reload, too", t => {
  const storage = {getItem: () => null, setItem: () => { throw new Error("quota") }}
  assert.deepEqual(page(t, {answer: STALE, storage}).went, [`${REFUSED_PAGE}?reason=stale`])
})

test("a stale page with unsaved text is held, and its button loads it again", t => {
  const state = page(t, {answer: STALE, unsaved: true})
  assert.deepEqual(state.notices, ["stale"])
  assert.deepEqual(state.went, [])
  // Trying again can't renew what vouched for it.
  const attempts = state.asked.length
  state.wait(120_000)
  assert.equal(state.asked.length, attempts)
  state.leave()
  assert.deepEqual(state.went, ["reload"])
})

test("a held page sent elsewhere stays whole, stops trying and is left by loading it again", t => {
  for (const answer of [{redirect: {to: "/sign-in"}}, {live_redirect: {to: "/x"}}, {reason: "stale"}]) {
    page.ticking = answer.redirect ? false : true
    const state = page(t, {unsaved: true})
    state.answer = answer
    state.wait(120_000)
    assert.deepEqual(state.notices, ["unlisted", "ended"])
    assert.deepEqual(state.went, [])
    assert.deepEqual(state.other, [])
    assert.equal(state.asked.length, 2)
    assert.equal(state.asks(), true)
    state.leave()
    assert.deepEqual(state.went, ["reload"])
  }
  page.ticking = false
})

test("a held page that meets a passing trouble goes on trying", t => {
  const state = page(t, {unsaved: true})
  state.answer = {reason: "reload", status: 429, token: "t"}
  state.wait(30_000)
  assert.deepEqual(state.other, [])
  assert.deepEqual(state.went, [])
  assert.equal(state.notices.at(-1), "unlisted")
  state.answer = null
  state.wait(31_000)
  assert.equal(state.joined(), true)
})

test("a held page the server hangs up on goes on trying, at its own pace", t => {
  const state = page(t, {unsaved: true})
  state.hangsUp = true
  state.wait(60_000)
  const attempts = state.asked.length
  assert.ok(attempts > 3 && attempts <= 9, `${attempts}`)
  state.hangsUp = false
  state.answer = null
  state.wait(31_000)
  assert.equal(state.joined(), true)
  assert.deepEqual(state.went, [])
})

test("once its text is gone, any other answer is LiveView's again", t => {
  const state = page(t, {unsaved: true})
  state.unsaved = false
  state.answer = {redirect: {to: "/sign-in"}}
  state.wait(5000)
  // LiveView leaves the channel then, which the stand-in here doesn't.
  assert.deepEqual(state.other[0], {redirect: {to: "/sign-in"}})
  assert.equal(state.held.at(-1), false)
})

test("an outage leaves the way back to the page that was open", t => {
  const {went} = page(t, {answer: UNAVAILABLE})
  assert.deepEqual(went, [`by button: ${REFUSED_PAGE}?reason=unavailable`])
})

test("a page without the notice asks once, and is held for whoever stays", t => {
  const state = page(t, {unsaved: true, hasNotice: false})
  state.wait(60_000)
  assert.deepEqual(state.went, [`by button: ${REFUSED_PAGE}`])
  assert.ok(state.asked.length > 3)
})

// What an input is to the code that compares it with what the server drew.
const drawnAs = value => ({
  tagName: "INPUT",
  type: "text",
  value,
  defaultValue: value,
  defaultChecked: false,
  isConnected: true,
  hasAttribute: () => false,
  cloneNode: () => ({}),
})

// The content editor's form, with a field the server's page puts back.
function editor({refused}) {
  const heard = {}
  const sent = []
  const form = {id: "f", querySelector: selector => (selector === "#form-unsaved" ? {} : null)}
  const title = {...drawnAs("Saved"), name: "form[title]", form}
  const slug = {...drawnAs("saved"), name: "form[slug]", form}
  for (const el of [title, slug]) el.dispatchEvent = ({type}) => sent.push(`${type} ${el.name} ${title.value}`)
  form.elements = [title, slug]
  const typing = watchTyping({
    win: {addEventListener: (name, fn) => (heard[name] = fn)},
    doc: {getElementById: id => (id === "f" ? form : null)},
  })
  const type = (el, value) => {
    el.value = value
    heard.input({target: el})
  }
  type(title, "Ty")
  type(slug, "ty")
  if (refused) typing.refused()
  assert.equal(typing.any(), true)
  type(title, "Typed")
  title.value = "Saved"
  slug.value = "saved"
  heard["phx:page-loading-stop"]({detail: {kind: "initial"}})
  return {typing, title, slug, sent}
}

test("what was typed before a refused first join is put back and sent once it is admitted", () => {
  const {typing, title, slug, sent} = editor({refused: true})
  assert.deepEqual([title.value, slug.value], ["Typed", "ty"])
  assert.deepEqual(sent, [
    "input form[title] Typed",
    "change form[title] Typed",
    "input form[slug] Typed",
    "change form[slug] Typed",
  ])
  assert.equal(typing.any(), false)
})

test("a page joined at its first attempt is left as LiveView draws it", () => {
  const {title, sent} = editor({refused: false})
  assert.equal(title.value, "Saved")
  assert.deepEqual(sent, [])
})

test("a page on its way in for a followed link is LiveView's to send on", t => {
  const refused = page(t, {inPage: false, unsaved: true})
  assert.deepEqual(refused.other, [UNLISTED])
  assert.deepEqual(refused.held, [])
})

test("and a stale one is loaded at its own address", t => {
  assert.deepEqual(page(t, {inPage: false, answer: STALE}).other, [{reason: "stale"}])
})

test("a page whose next one never comes takes typing again and goes on trying", t => {
  const state = page(t)
  state.answer = null
  state.wait(GIVE_UP_MS + 100)
  assert.equal(state.stopped, 1)
  assert.equal(state.frozen, false)
  assert.equal(state.joined(), true)
  assert.deepEqual(state.went, [REFUSED_PAGE])
})

// What `watchRefusals` relies on in LiveView, which no public API gives.
test("LiveView still makes and refuses its root views the same way", () => {
  const source = readFileSync(
    new URL("../../deps/phoenix_live_view/priv/static/phoenix_live_view.esm.js", import.meta.url),
    "utf8"
  )
  assert.match(source, /\n {2}newRootView\(el, flash, liveReferer\) \{\s+const view = new View\(/)
  assert.equal(source.match(/new View\(el, this, null/g).length, 1)
  assert.ok(source.match(/this\.newRootView\(/g).length >= 3)
  assert.match(source, /error: \(error\) => this\.onJoinError\(error\)/)
  assert.match(source, /\n {2}onJoinError\(resp\) \{/)
  assert.match(source, /resp\.reason === "unauthorized" \|\| resp\.reason === "stale"/)
  assert.match(source, /if \(resp\.redirect\) \{\s+return this\.onRedirect\(resp\.redirect\)/)
})

const isTicked = el => ["checkbox", "radio"].includes(el.type)

// Forms outside the content editor. `attributes` are the form's.
function plain(attributes = {"phx-submit": "save"}) {
  const state = {back: null, lost: 0, errors: false, flash: null, online: true}
  const heard = {}
  const sent = []
  const form = {
    id: "profile",
    method: "get",
    getAttribute: name => attributes[name] ?? null,
    querySelector: selector => (selector === "[aria-invalid=true]" && state.errors ? {} : null),
    elements: [],
  }
  const input = (name, value, more = {}) => {
    const el = {
      ...drawnAs(value),
      name,
      form,
      getAttribute: () => null,
      dispatchEvent: ({type}) => sent.push(`${type} ${name} ${el.value}`),
      ...more,
    }
    form.elements.push(el)
    return el
  }
  state.back = form
  const typing = watchTyping({
    win: {addEventListener: (name, fn) => (heard[name] = fn)},
    doc: {getElementById: id => (id === "flash-error" ? state.flash : state.back)},
    lost: () => (state.lost += 1),
    online: () => state.online,
  })
  return {
    typing,
    state,
    sent,
    form,
    input,
    type: (el, value) => {
      if (el.type === "radio") form.elements.forEach(other => other.name === el.name && (other.checked = other === el))
      else el.value = value
      heard.input({target: el})
    },
    joined: () => heard["phx:page-loading-stop"]({detail: {kind: "initial"}}),
    submit: () => heard.submit({target: form}),
    // The server draws it, over whatever is in it.
    draw: (el, value) => {
      if (isTicked(el)) {
        noteRendered(el, {...el, defaultChecked: value})
        el.checked = value
      } else {
        noteRendered(el, {...el, defaultValue: value})
        el.value = value
      }
    },
    followed: () => heard["phx:page-loading-start"]({detail: {kind: "redirect"}}),
  }
}

test("a form that sends nothing until it is submitted counts, and comes back after a refusal", () => {
  const page = plain()
  const summary = page.input("profile[summary]", "Old")
  page.joined()
  assert.equal(page.typing.any(), false)
  page.type(summary, "New")
  assert.equal(page.typing.any(), true)
  page.typing.refused()
  page.type(summary, "New, and more")
  summary.value = "Old"
  page.joined()
  assert.equal(summary.value, "New, and more")
  assert.equal(page.state.lost, 0)
  // It is still to be submitted, and the connection may be refused once more.
  page.type(summary, summary.value)
  assert.equal(page.typing.any(), true)
})

test("what the server put back, took away or replaced is not kept", () => {
  const page = plain()
  const email = page.input("invite[email]", "")
  const gone = page.input("invite[note]", "")
  page.type(email, "ada@example.com")
  page.type(gone, "Hello")
  email.value = ""
  gone.isConnected = false
  assert.equal(page.typing.any(), false)
  page.typing.refused()
  page.joined()
  assert.deepEqual([email.value, page.sent], ["", []])
})

test("nor is what is left behind, a password, or a form that has its own keeper", () => {
  const page = plain()
  const summary = page.input("profile[summary]", "Old")
  page.type(summary, "New")
  page.followed()
  assert.equal(page.typing.any(), false)
  page.type(page.input("user[password]", "", {type: "password"}), "secret")
  assert.equal(page.typing.any(), false)

  const live = plain({"phx-submit": "save", "phx-change": "validate"})
  live.type(live.input("site[name]", ""), "Kiln")
  assert.equal(live.typing.any(), false)

  const search = plain({})
  search.type(search.input("q", ""), "kiln")
  assert.equal(search.typing.any(), false)
})

test("only the last radio chosen of a group comes back", () => {
  const page = plain()
  const [one, two] = ["one", "two"].map(value => page.input("pick", value, {type: "radio", checked: false}))
  page.type(one)
  page.type(two)
  page.type(one)
  page.typing.refused()
  one.checked = false
  two.checked = false
  page.joined()
  assert.equal(one.checked, true)
  assert.deepEqual(page.sent, ["input pick one", "change pick one"])
})

test("text whose form did not come back is said to be lost", () => {
  const page = plain()
  const note = page.input("note", "")
  page.joined()
  page.type(note, "Typed")
  page.typing.refused()
  note.isConnected = false
  page.state.back = null
  page.joined()
  assert.equal(page.state.lost, 1)
  page.joined()
  assert.equal(page.state.lost, 1)
})

// The audiences of an account, one box each.
const box = (page, name) => page.input(name, "true", {type: "checkbox", checked: false})
const tick = (page, el, on = true) => {
  el.checked = on
  page.type(el, el.value)
}

test("what was saved is not unsaved, and is not put back over a later change", () => {
  const page = plain()
  const members = box(page, "members")
  page.joined()
  tick(page, members)
  page.submit()
  page.draw(members, true)
  assert.equal(page.typing.any(), false)
  page.typing.refused()
  // Somebody else takes it away meanwhile.
  page.draw(members, false)
  page.joined()
  assert.equal(members.checked, false)
  assert.deepEqual([page.state.lost, page.sent], [0, []])
})

test("what the server changed since it was typed is not put back, and that is said", () => {
  const page = plain()
  const summary = page.input("summary", "Old")
  page.joined()
  page.type(summary, "Mine")
  page.typing.refused()
  page.draw(summary, "Theirs")
  // The field in use keeps its text through a patch.
  summary.value = "Mine"
  page.joined()
  assert.equal(summary.value, "Theirs")
  assert.deepEqual([page.state.lost, page.sent], [1, []])
})

test("what was submitted right before the refusal is not put back either", () => {
  const page = plain()
  const members = box(page, "members")
  page.joined()
  tick(page, members)
  page.submit()
  // No answer came. It was saved, and taken away again, for all this page knows.
  assert.equal(page.typing.any(), true)
  page.typing.refused()
  page.draw(members, false)
  page.joined()
  assert.equal(members.checked, false)
  assert.equal(page.state.lost, 1)
})

test("nor called lost when the save had arrived", () => {
  const page = plain()
  const members = box(page, "members")
  tick(page, members)
  page.submit()
  page.typing.refused()
  page.draw(members, true)
  page.joined()
  assert.equal(members.checked, true)
  assert.equal(page.state.lost, 0)
})

test("a form submitted with nobody to take it is still to be saved", () => {
  const page = plain()
  const members = box(page, "members")
  tick(page, members)
  page.state.online = false
  page.submit()
  page.typing.refused()
  page.draw(members, false)
  page.joined()
  assert.equal(members.checked, true)
  assert.equal(page.state.lost, 0)
})

test("a form sent back with errors is not saved, though it is drawn as typed", () => {
  const page = plain()
  const url = page.input("url", "Old")
  page.type(url, "Wrong")
  page.submit()
  page.state.errors = true
  page.draw(url, "Wrong")
  assert.equal(page.typing.any(), true)
  page.type(url, "Better")
  page.typing.refused()
  page.state.errors = false
  page.draw(url, "Old")
  page.joined()
  assert.equal(url.value, "Better")
  assert.equal(page.state.lost, 0)
})

test("typing after a save goes on from what was saved", () => {
  const page = plain()
  const summary = page.input("summary", "Old")
  page.type(summary, "Saved")
  page.submit()
  page.draw(summary, "Saved")
  page.type(summary, "Saved, and more")
  page.typing.refused()
  page.draw(summary, "Saved")
  page.joined()
  assert.equal(summary.value, "Saved, and more")
  assert.equal(page.state.lost, 0)
})

test("another choice of a radio group is a change of the group", () => {
  const page = plain()
  const [one, two, three] = ["one", "two", "three"].map(value =>
    page.input("pick", value, {type: "radio", checked: value === "one", defaultChecked: value === "one"})
  )
  page.type(two)
  page.typing.refused()
  page.draw(one, false)
  page.draw(two, false)
  page.draw(three, true)
  page.joined()
  assert.deepEqual([one, two, three].map(el => el.checked), [false, false, true])
  assert.equal(page.state.lost, 1)
})

test("a save refused in a flash holds the page, and is not put back", () => {
  const page = plain()
  const url = page.input("url", "Old")
  page.type(url, "Wrong")
  page.submit()
  page.draw(url, "Wrong")
  assert.equal(page.typing.any(), false)
  page.state.flash = {}
  assert.equal(page.typing.any(), true)
  page.typing.refused()
  page.state.flash = null
  page.draw(url, "Old")
  page.joined()
  assert.equal(url.value, "Old")
  assert.equal(page.state.lost, 1)
})
