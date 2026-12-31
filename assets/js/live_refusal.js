// What a page does when the site's admin allowlist refuses its live connection
// (#4093). The page itself was admitted: a network with IPv4 and IPv6 can use
// one for the page and the other for the connection.
//
// The server answers such a join with a redirect to `REFUSED_PAGE`
// (`KilnCMSWeb.AdminAllowlist`), which names the cause and connects to nothing.
// Left to itself, LiveView goes there, and unsaved text goes with the page. Here:
//
//   * nothing unsaved: the page goes there at once;
//   * something unsaved: the page stays, says why, and connects again after waits
//     that grow (./kept_line.js). Always a new connection, since the address
//     belongs to the connection. One that is admitted takes the text up as after
//     any drop. Whoever leaves gets the browser's own question.
//
// "Stale" is the page's fault and not the network's: what vouched for the page has
// run out, or is for an address no longer listed. Loading it again gets a new
// voucher, so that is done, once in five minutes as in ./collab_refusal.js. Trying
// again can't, so a held page then says that it has to be loaded again. It says so
// too when the server sends a held page elsewhere, to sign in say: LiveView would
// go there, and by then have taken the page apart for whoever chooses to stay.
//
// None of this lets anybody in: the server has refused the join by now, and
// judges every one that follows.
import {GIVE_UP_MS, RELOAD_MEMORY_MS} from "./collab_refusal.js"
import {drawn, has, isTick, show, showServers, valueOf} from "./held_typing.js"
import {wait} from "./kept_line.js"

export const REFUSED_PAGE = "/editor/connection-refused"
const RELOADED_AT = "kiln:live-refused-reload"

// Why the join was refused ("unlisted", "unavailable" or "stale"), or null for
// any other answer.
export function causeOf(response) {
  const to = response?.redirect?.to
  if (typeof to !== "string" || to.split("?")[0] !== REFUSED_PAGE) return null
  const reason = new URLSearchParams(to.split("?")[1]).get("reason")
  return ["unavailable", "stale"].includes(reason) ? reason : "unlisted"
}

export function watchRefusals(
  liveSocket,
  {hasUnsaved, storage, notify, hold, freeze, win = window, now = Date.now, timers = globalThis}
) {
  const {socket} = liveSocket
  // While the page is held: the cause, the address of the page that explains it,
  // and whether trying again is no use (`ended`).
  let held = null
  let attempts = 0
  let retry = null
  let going = false

  const question = event => {
    if (!held || !hasUnsaved()) return
    event.preventDefault()
    event.returnValue = ""
  }

  const stopTrying = () => {
    timers.clearTimeout(retry)
    retry = null
  }

  const connectLater = () => {
    stopTrying()
    attempts += 1
    retry = timers.setTimeout(() => {
      retry = null
      liveSocket.connect()
    }, wait(attempts - 1))
  }

  const release = () => {
    if (!held) return
    held = null
    attempts = 0
    stopTrying()
    win.removeEventListener("beforeunload", question)
    hold(false)
    notify(null)
  }

  const reloadedJustNow = () => {
    const at = storage.getItem(RELOADED_AT)
    const age = now() - Number(at)
    return at !== null && age >= 0 && age < RELOAD_MEMORY_MS
  }

  // Whether the page may be loaded again for a new voucher, noting that it was.
  const mayReload = () => {
    if (!storage || reloadedJustNow()) return false
    try {
      storage.setItem(RELOADED_AT, String(now()))
      return true
    } catch (_) {
      return false
    }
  }

  const go = (cause, to) => {
    release()
    going = true
    hold(true)
    freeze(true)
    if (cause === "stale" && mayReload()) win.location.reload()
    // An outage passes: Back then returns to the page that was open.
    else if (cause === "unavailable") win.location.assign(to)
    else win.location.replace(to)
    // The next page never came: this one goes on trying.
    timers.setTimeout(() => {
      win.stop()
      going = false
      hold(false)
      freeze(false)
      liveSocket.connect()
    }, GIVE_UP_MS)
  }

  // The button of the notice. What is unsaved is the browser's to ask about.
  const leave = () => {
    if (!held) return
    if (held.ended) win.location.reload()
    else win.location.assign(held.to)
  }

  const stay = next => {
    const first = !held
    if (first) {
      win.addEventListener("beforeunload", question)
      hold(true)
    }
    held = next
    if (held.ended) stopTrying()
    else connectLater()
    // A plugin's page may have no notice to say it with. The browser's question
    // is all that is left then.
    if (!notify(held.cause) && first) leave()
  }

  const refused = (cause, to) => {
    if (going) return
    // Phoenix would knock again on this connection, from the same address.
    liveSocket.disconnect()
    if (!hasUnsaved()) return go(cause, to)
    stay({cause, to, ended: cause === "stale"})
  }

  // Any other answer to a held page: somewhere else to go, or a passing trouble.
  const answered = response => {
    liveSocket.disconnect()
    const elsewhere =
      response.redirect || response.live_redirect || ["stale", "unauthorized"].includes(response.reason)
    if (elsewhere) stay({...held, cause: "ended", ended: true})
    else connectLater()
  }

  // Joined, not merely open: the socket opens for a page that is refused too.
  socket.onMessage(() => {
    if (!going && liveSocket.main?.channel.state === "joined") release()
  })

  // The server hung up on a held page before it answered. LiveView would load the
  // page again for that, which it may only decide after this.
  socket.onClose(event => {
    if (event?.code !== 1000 || !held || held.ended || retry) return
    connectLater()
    timers.setTimeout(() => {
      if (held && socket.connectionState() === "closed") liveSocket.disconnect()
    }, 0)
  })

  // LiveView keeps these two to itself; `live_refusal.test.mjs` fails when an
  // upgrade changes them.
  const newRootView = liveSocket.newRootView
  liveSocket.newRootView = function (...args) {
    const view = newRootView.apply(this, args)
    const onJoinError = view.onJoinError
    view.onJoinError = function (response) {
      const cause = causeOf(response)
      // A view on its way in, for a link the person followed: the page they
      // left has nothing to keep, and LiveView knows where they were going.
      if (!this.el.isConnected)
        return onJoinError.call(this, cause === "stale" ? {reason: "stale"} : response)
      if (cause) return refused(cause, response.redirect.to)
      if (held && hasUnsaved()) return answered(response)
      release()
      return onJoinError.call(this, response)
    }
    return view
  }

  return {leave}
}

// What is typed where nothing else would bring it back once a refused page is let
// in, which draws the page as the server has it:
//
//   * forms that send nothing until they are submitted, at any time;
//   * the content editor before its page was joined for the first time. LiveView
//     brings back a form only from the second join on, and the form's own
//     bookkeeping (./form_unsaved.js) starts with the first.
//
// It is never put over something the server has changed since it was typed: the next
// save would undo what somebody else did, a permission taken away say. Nor is
// what was submitted right before the refusal, which may have been saved and
// changed again. Either is said to be `lost`, and so is what finds no place on the
// page. Forms that send each change have ./held_typing.js. A password is not text
// to keep.
export function watchTyping({win = window, doc = document, lost = () => {}, online = () => true} = {}) {
  // Input -> what was typed into it (`value`, `now`), over what (`base`), and
  // whether it was submitted since (`sent`).
  const typed = new Map()
  let refused = false
  let joined = false

  const kept = el => {
    if (!el?.name || !el.form || ["file", "password", "hidden", "search"].includes(el.type)) return false
    if (el.form.querySelector("#form-unsaved")) return !joined
    if (el.getAttribute("phx-change") || el.form.getAttribute("phx-change")) return false
    return !!el.form.getAttribute("phx-submit") || el.form.method === "post"
  }

  // A form the server sent back with errors is drawn with what was typed.
  const rejected = form => !!form.querySelector("[aria-invalid=true]")
  // Some forms say it in a flash alone, which may as well be about something else: the
  // page is held for that, but nothing is put back on the strength of it.
  const saved = el =>
    drawn(el) === has(el) && !rejected(el.form) && !doc.getElementById("flash-error")

  const heard = ({target: el}) => {
    if (!kept(el)) return
    let before = typed.get(el)
    // Of a group of radios only the last one chosen counts.
    if (el.type === "radio")
      for (const [other, note] of typed)
        if (other.type === "radio" && other.name === el.name && other.form === el.form) {
          before = note
          typed.delete(other)
        }
    // Still the same typing, unless a save came between.
    const goesOn = before && (rejected(el.form) || (!before.sent && before.now !== drawn(el)))
    typed.set(el, {
      value: valueOf(el),
      now: has(el),
      base: goesOn ? before.base : drawn(el),
      form: el.form.id,
      sent: false,
    })
  }
  win.addEventListener("input", heard, true)
  win.addEventListener("change", heard, true)

  // With nobody to take it, it is not sent.
  const submitted = ({target: form}) => {
    if (refused || !online()) return
    for (const [el, note] of typed) if (el.form === form) note.sent = true
  }
  win.addEventListener("submit", submitted, true)

  // Not what has gone from the page, was put back by the server, or is what the
  // server has.
  const current = () => [...typed].filter(([el, {now}]) => el.isConnected && has(el) === now && !saved(el))

  win.addEventListener("phx:page-loading-start", ({detail}) => {
    if (detail?.kind === "redirect") typed.clear()
  })

  // The input as the page has it now, which may have been drawn again.
  const placeOf = (el, {form}) =>
    el.isConnected
      ? el
      : [...(doc.getElementById(form)?.elements ?? [])].find(
          other => other.name === el.name && (!isTick(el) || other.value === el.value)
        )

  // Whether it is put back. One that the server has by now needs nothing.
  const putBack = (el, {value, now, base, sent}) => {
    if (!sent && drawn(el) === base) show(el, value)
    if (has(el) === now && (drawn(el) === now || (!sent && drawn(el) === base))) return true
    showServers(el)
    return false
  }

  win.addEventListener("phx:page-loading-stop", ({detail}) => {
    if (detail?.kind !== "initial") return
    joined = true
    // A page that was not refused is as LiveView leaves it.
    if (!refused) return [...typed.keys()].forEach(el => kept(el) || typed.delete(el))
    refused = false
    const notes = [...typed].map(([el, note]) => [placeOf(el, note), note])
    typed.clear()
    // All of them first: each event sends the whole form.
    const back = notes.filter(([el, note]) => el && putBack(el, note))
    if (back.length < notes.length) lost()
    back.forEach(([el]) => {
      el.dispatchEvent(new Event("input", {bubbles: true}))
      el.dispatchEvent(new Event("change", {bubbles: true}))
    })
  })

  return {
    any: () => current().length > 0,
    joined: () => joined,
    // From here on the page is to come back as it is now.
    refused: () => {
      if (refused) return
      refused = true
      const now = new Set(current().map(([el]) => el))
      for (const [el, note] of [...typed]) {
        if (!now.has(el)) typed.delete(el)
        else if (rejected(el.form)) note.sent = false
      }
    },
  }
}
