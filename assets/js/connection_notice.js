// The connection notices: "We can't find the internet" (#client-error) and
// "Something went wrong!" (#server-error), from `Layouts.flash_group/1`.
//
// LiveView marks the main view `phx-client-error` while the line is down and
// `phx-server-error` while the line is up but the view cannot be opened. Both
// also happen for a moment on a perfectly healthy page: the first connection
// can take a beat, and a line that drops comes back on its own. LiveView's own
// `phx-disconnected` waits half a second before it speaks, which is too short
// for either, so testers saw both notices flash on a page that worked (#1821).
//
// So a notice comes up only once the view has been in trouble for `grace` ms
// without a break, and only the one for the trouble it is in now (#1784): a
// line that comes back and then fails to rejoin is one outage that changes its
// name, not two. The moment the view is connected again, both go.
//
// Each notice carries a "Try again" button. A line that is down is built again
// at once, rather than at the end of Phoenix's back-off; a page the server
// could not open is reloaded, since a new connection would be refused the same
// way. Not one with unsaved text, which only a new connection keeps.

// A third notice, #undecided-notice, is about a line that works: the server can't
// tell whether the person may still be here and takes nothing in until it can
// (`KilnCMSWeb.RoleExpiry`, `KilnCMSWeb.IdleSession`, `KilnCMSWeb.AccessHold`). Shown from here because a patch would draw the page
// over what was typed. The page that comes after has it hidden. No upload starts
// while it is up (`holdUploads`): LiveView draws the page for one, and that puts
// every field but the focused one back to what the server has.

// And a fourth, #refused-notice: the site's admin allowlist refuses the page's
// live connection while it holds something unsaved (./live_refusal.js), which
// says so through `kiln:live-refused`. It names the cause, so it comes at once and
// keeps the other three down, which would blame the internet or the server.

// A browser test may shorten this through `window.__lineTiming.notice` before
// the page scripts run, like the liveness clock (liveness.js).
const GRACE_MS = 2500

const NOTICES = {client: "client-error", server: "server-error"}

// Which trouble the view is in, read from the classes LiveView keeps current
// on the container: "server", "client", or null for none.
export function troubleOf(main) {
  if (!main) return null
  if (main.classList.contains("phx-server-error")) return "server"
  if (main.classList.contains("phx-client-error")) return "client"
  return null
}

// What to show, given the trouble now and how long the view has been in some
// trouble without a break. On its own so the rule reads without a browser.
export function noticeFor(trouble, troubledMs, grace = GRACE_MS) {
  return trouble && troubledMs >= grace ? trouble : null
}

const undecidedNotice = () => document.getElementById("undecided-notice")

// Whether an upload must wait, saying why again if so: put back in its place,
// the text is read out once more, and it blinks for who can see it.
export function uploadMustWait() {
  const el = undecidedNotice()
  if (!el || el.hidden) return false
  el.replaceChildren(...el.childNodes)
  el.animate?.([{opacity: 0.2}, {opacity: 1}], 400)
  return true
}

const isFileInput = el => el instanceof HTMLInputElement && el.type === "file"

// Ahead of LiveView, which listens on the window too, but on the way back up.
// Pictures for the text of a page come another way (body_image_uploader.js).
function holdUploads() {
  const hold = e => {
    e.preventDefault()
    e.stopImmediatePropagation()
  }
  window.addEventListener("click", e => {
    if (isFileInput(e.target) && uploadMustWait()) hold(e)
  }, true)

  // From a file dialog that was open already.
  for (const type of ["input", "change"]) {
    window.addEventListener(type, e => {
      if (!isFileInput(e.target) || !e.target.files.length || !uploadMustWait()) return
      hold(e)
      e.target.value = ""
    }, true)
  }

  window.addEventListener("drop", e => {
    const zone = e.target instanceof Element && e.target.closest("[phx-drop-target]")
    if (!zone || !e.dataTransfer?.files.length || !uploadMustWait()) return
    // LiveView still has to end the drag, and takes no files for a disabled
    // input.
    const input = document.getElementById(zone.getAttribute("phx-drop-target"))
    if (!input || input.disabled) return
    input.disabled = true
    setTimeout(() => (input.disabled = false))
  }, true)
}

export function watchConnectionNotices(liveSocket, hasUnsaved = () => false) {
  const grace = (globalThis.window?.__lineTiming || {}).notice ?? GRACE_MS
  const main = () => document.querySelector("[data-phx-main]")

  // When the current unbroken stretch of trouble began, or null when there is
  // none.
  let troubleSince = null
  let timer = null
  let refused = null

  function show(kind) {
    for (const [name, id] of Object.entries(NOTICES)) {
      const el = document.getElementById(id)
      if (el) el.hidden = name !== kind
    }
  }

  function check() {
    const trouble = refused ? null : troubleOf(main())

    if (!trouble) {
      troubleSince = null
      clearTimeout(timer)
      timer = null
      show(null)
      return
    }

    // One notice at a time: the outage has its own.
    undecided(false)
    const now = Date.now()
    if (troubleSince === null) troubleSince = now
    const kind = noticeFor(trouble, now - troubleSince, grace)
    show(kind)

    if (!kind && timer === null) {
      timer = setTimeout(() => {
        timer = null
        check()
      }, grace - (now - troubleSince))
    }
  }

  function retry(button) {
    const kind = troubleOf(main())
    if (kind === "server" && !hasUnsaved()) {
      window.location.reload()
      return
    }
    if (!kind || !liveSocket) return
    // Down and straight up again, the way the liveness watchdog rebuilds a
    // quiet line: `disconnect` cancels the back-off wait and `connect` tries
    // now. `disconnect` also marks the close as deliberate, which would stop
    // Phoenix reconnecting if this try fails too, so that mark comes off.
    button.disabled = true
    const line = liveSocket.socket
    liveSocket.disconnect(() => {
      line.closeWasClean = false
      liveSocket.connect()
      setTimeout(() => (button.disabled = false), 1000)
    })
  }

  // A patch puts the notice back to hidden, but none comes while it is up.
  window.addEventListener("kiln:live-refused", ({detail: {cause}}) => {
    refused = cause
    const el = document.getElementById("refused-notice")
    if (el) {
      el.querySelectorAll("[data-cause]").forEach(part => {
        part.hidden = !part.dataset.cause.split(" ").includes(cause)
      })
      el.hidden = !cause
    }
    if (cause) undecided(false)
    check()
  })

  const undecided = on => {
    const el = undecidedNotice()
    if (el) el.hidden = !on
  }
  window.addEventListener("phx:kiln:undecided", () => !refused && undecided(true))
  window.addEventListener("phx:kiln:decided", () => undecided(false))
  holdUploads()

  document.addEventListener("click", e => {
    const button = e.target instanceof Element && e.target.closest("[data-connection-retry]")
    if (button) {
      e.preventDefault()
      retry(button)
    }
  })

  // The container's class is the signal; a live navigation swaps the
  // container itself, so the whole tree is watched, and a burst of changes is
  // read once.
  let queued = false
  new MutationObserver(() => {
    if (queued) return
    queued = true
    queueMicrotask(() => {
      queued = false
      check()
    })
  }).observe(document.body, {
    subtree: true,
    childList: true,
    attributes: true,
    attributeFilter: ["class"],
  })

  check()
}
