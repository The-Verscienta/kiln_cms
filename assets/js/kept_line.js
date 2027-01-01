// The server closes the line of a person whose role changed, and LiveView
// answers that close (code 1000) by loading the page again, in a few seconds.
// That would take unsaved text with it (#3972). A page with some, at the close
// or typed in those seconds, connects again instead, as after any other drop:
// the new process checks the person as a new page would, and sends them away
// if they may no longer be there.
//
// A page that can't be joined (its mount fails, during a database outage say)
// ends in such a close too: LiveView hangs up to load it again, and the server
// answers with 1000. The text stays then as well, and each attempt waits longer
// than the last, until the page has been joined.

// A page held because its connection is refused has its own pace (./live_refusal.js).
import {pageHeld} from "./leaving.js"

// A second at first, 20 at most, give or take half: not every page at once.
export const wait = failed => Math.min(2 ** failed, 20) * (500 + Math.random() * 1000)

export function keepUnsavedLine(liveSocket, hasUnsaved) {
  const {socket} = liveSocket
  // Closes since the page was last joined.
  let closes = 0
  let closed = false
  let timer = null

  const connectIn = ms => {
    clearTimeout(timer)
    // Calls LiveView's reload off, which it may only set after this. Not when
    // somebody else (./liveness.js) is connecting by then.
    setTimeout(() => {
      if (closed && socket.connectionState() === "closed") liveSocket.disconnect()
    }, 0)
    timer = setTimeout(() => {
      timer = null
      if (closed && socket.connectionState() !== "connecting") liveSocket.connect()
    }, ms)
  }

  socket.onOpen(() => (closed = false))
  // The socket opens for a page that can't be joined too, so not in `onOpen`.
  socket.onMessage(() => {
    if (liveSocket.main?.channel.state === "joined") closes = 0
  })
  socket.onClose(event => {
    if (event?.code !== 1000 || pageHeld()) return
    closed = true
    closes += 1
    if (hasUnsaved()) connectIn(wait(closes - 1))
  })

  const typed = () => {
    if (closed && !timer && !pageHeld() && hasUnsaved()) connectIn(closes > 1 ? wait(closes - 1) : 0)
  }
  for (const name of ["input", "change", "kiln:typed"]) window.addEventListener(name, typed)
}
