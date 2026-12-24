// @ts-check
// A LiveView connection under the test's control, for the specs about what the
// content editor does with a dropped line (#3877, #3972).

// Hold back the LiveView events `hold` names on their way to the server, from
// the pages loaded after this call; `release` sends them on, in order.
// `sent` is the page's frames that hold some text, held ones included.
// `received` is whether the server has sent a frame holding some text, and
// `longest` how long the longest one from the page was. `cut`
// drops the line and keeps it down until the function it returns is called.
// `slow` makes every frame take that many milliseconds, each way. `linger` is
// how long the server takes to notice that the line is gone. `evict` closes the
// line as the server does to a person whose role changed
// (`KilnCMS.Accounts.SessionEviction`): 1000, which LiveView answers with a
// page reload instead of a rejoin. `refuse` answers every join as the server does
// for a page whose mount raises, until called with false.
async function controlLine(page) {
  const line = {hold: [], held: [], ws: null, down: null, refuse: false, refused: 0, sent: [], received: [], longest: 0, latency: 0, linger: 0};
  const later = send => (line.latency ? setTimeout(send, line.latency) : send());
  await page.routeWebSocket(/\/live\/websocket/, async ws => {
    if (line.down) await line.down;
    const server = ws.connectToServer();
    line.ws = ws;
    ws.onClose(() => setTimeout(() => server.close(), line.linger));
    ws.onMessage(message => {
      line.sent.push(String(message));
      line.longest = Math.max(line.longest, message.length);
      const frame = typeof message === "string" ? JSON.parse(message) : null;
      if (frame?.[3] === "phx_join" && line.refuse) {
        const [joinRef, ref, topic] = frame;
        const reply = {status: "error", response: {reason: "join crashed"}};
        line.refused += 1;
        ws.send(JSON.stringify([joinRef, ref, topic, "phx_reply", reply]));
      } else if (frame?.[3] === "event" && line.hold.includes(frame[4].event)) {
        line.held.push(() => server.send(message));
      } else {
        later(() => server.send(message));
      }
    });
    server.onMessage(message => {
      line.received.push(String(message));
      later(() => ws.send(message));
    });
  });
  return {
    hold: (...events) => (line.hold = events),
    slow: ms => (line.latency = ms),
    linger: ms => (line.linger = ms),
    held: () => line.held.length,
    sent: text => line.sent.filter(message => message.includes(text)),
    received: text => line.received.some(message => message.includes(text)),
    longest: () => line.longest,
    refuse: (on = true) => (line.refuse = on),
    refused: () => line.refused,
    release: () => {
      line.hold = [];
      line.held.splice(0).forEach(send => send());
    },
    // What was held is lost with its line.
    drop: () => (line.held = []),
    evict: () => line.ws.close({code: 1000}),
    cut: async () => {
      let restore;
      line.down = new Promise(resolve => (restore = resolve));
      // An abnormal close, as a lost network gives: see editor_body_upload.spec.js.
      await page.evaluate(() =>
        /** @type {any} */ (window).liveSocket.socket.conn.onclose({
          code: 1006,
          reason: "abnormal",
          wasClean: false,
        })
      );
      return () => {
        line.down = null;
        restore();
      };
    },
  };
}

module.exports = { controlLine };
