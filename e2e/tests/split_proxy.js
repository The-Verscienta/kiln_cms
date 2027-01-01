// @ts-check
// A reverse proxy in front of the server that names one client address for
// pages and another for WebSocket handshakes, as a network with IPv4 and IPv6
// can (#4093). A real one, because Playwright's `extraHTTPHeaders` are not sent
// on a WebSocket handshake. The server has to trust 127.0.0.1 as a proxy, which
// `/dev/e2e-allowlist` (KilnCMSWeb.Plugs.E2EAllowlist) sees to.
const http = require("http");
const net = require("net");

// `socketIp` can be changed at any time, for the handshakes that follow. `cut`
// drops every WebSocket and lets none through until `restore`: those that ask
// meanwhile wait.
// `sockets` counts the /live handshakes, `longPolls` the requests of Phoenix's
// fallback, which goes over HTTP and so from the page's address.
async function startSplitProxy(baseURL, { pageIp, socketIp }) {
  const { hostname, port } = new URL(baseURL);
  const target = { host: hostname, port: Number(port) || 80 };
  const open = new Set();
  const proxy = { url: "", socketIp, sockets: 0, longPolls: 0, cut: () => {}, restore: () => {}, close: async () => {} };
  const webSockets = new Set();
  /** @type {(() => void)[] | null} */
  let waiting = null;

  const server = http.createServer((req, res) => {
    if (req.url?.startsWith("/live/longpoll")) proxy.longPolls += 1;
    const headers = { ...req.headers, "x-forwarded-for": pageIp };
    const upstream = http.request({ ...target, method: req.method, path: req.url, headers }, answer => {
      res.writeHead(answer.statusCode || 502, answer.rawHeaders);
      answer.pipe(res);
    });
    upstream.on("error", () => res.destroy());
    req.pipe(upstream);
  });

  server.on("connection", socket => {
    open.add(socket);
    socket.on("close", () => open.delete(socket));
  });

  const connect = (req, socket, head) => {
    if (socket.destroyed) return;
    webSockets.add(socket);
    if (req.url?.startsWith("/live/websocket")) proxy.sockets += 1;
    const upstream = net.connect(target.port, target.host, () => {
      const lines = [`${req.method} ${req.url} HTTP/1.1`, `x-forwarded-for: ${proxy.socketIp}`];
      for (let i = 0; i < req.rawHeaders.length; i += 2) {
        lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
      }
      upstream.write(lines.join("\r\n") + "\r\n\r\n");
      upstream.write(head);
      upstream.pipe(socket).pipe(upstream);
    });
    upstream.on("error", () => socket.destroy());
    socket.on("error", () => upstream.destroy());
    socket.on("close", () => {
      webSockets.delete(socket);
      upstream.destroy();
    });
  };

  server.on("upgrade", (req, socket, head) => {
    socket.on("error", () => socket.destroy());
    if (waiting) waiting.push(() => connect(req, socket, head));
    else connect(req, socket, head);
  });

  proxy.cut = () => {
    waiting ||= [];
    for (const socket of webSockets) socket.destroy();
  };
  proxy.restore = () => {
    const ready = waiting || [];
    waiting = null;
    ready.forEach(go => go());
  };

  await new Promise(done => server.listen(0, "127.0.0.1", () => done(undefined)));
  const address = /** @type {import("net").AddressInfo} */ (server.address());
  proxy.url = `http://localhost:${address.port}`;
  proxy.close = async () => {
    for (const socket of open) socket.destroy();
    await new Promise(done => server.close(done));
  };
  return proxy;
}

module.exports = { startSplitProxy };
