// The server closes the line of a person whose role changed, and LiveView
// answers that close (code 1000) by loading the page again, in a few seconds.
// That would take unsaved text with it (#3972). A page with some, at the close
// or typed in those seconds, connects again instead, as after any other drop:
// the new process checks the person as a new page would, and sends them away
// if they may no longer be there.
//
// LiveView watches for that close until the first `disconnect`, so a page that
// was kept once is kept from then on.
export function keepUnsavedLine(liveSocket, hasUnsaved) {
  const {socket} = liveSocket
  let closed = false
  let kept = false

  // `disconnect` calls LiveView's reload off.
  const connect = () => {
    if (!closed) return
    closed = false
    liveSocket.disconnect(() => {
      // Private to Phoenix: check it on upgrades. A socket whose close counts
      // as clean does not try again when connecting fails.
      socket.closeWasClean = false
      liveSocket.connect()
    })
  }

  socket.onOpen(() => (closed = false))
  socket.onClose(event => {
    if (event?.code !== 1000) return
    closed = true
    kept ||= hasUnsaved()
    // Not every page at once.
    if (kept) setTimeout(connect, 500 + Math.random() * 1000)
  })

  const typed = () => {
    if (!closed || kept || !hasUnsaved()) return
    kept = true
    connect()
  }
  for (const name of ["input", "change", "kiln:typed"]) window.addEventListener(name, typed)
}
