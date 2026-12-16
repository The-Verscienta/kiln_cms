/*!
 * Kiln visual-editing bridge (#355) — https://github.com/The-Verscienta/kiln_cms
 *
 * A dependency-free overlay an EXTERNAL headless front end embeds to get
 * in-context editing against a Kiln site. It:
 *
 *   1. decodes the invisible stega field-mapping Kiln bakes into the annotated
 *      preview (`GET /api/visual-editing/:type/:slug`) — or reads explicit
 *      `data-kiln-*` attributes the front end sets — to learn which Kiln field a
 *      rendered value came from;
 *   2. in edit mode, outlines editable regions and, on click, deep-links to the
 *      Kiln editor focused on that field (`/editor/site/:type/:slug?focus=<block>`);
 *   3. optionally opens a live-preview WebSocket (`/ws/bridge`) so the page can
 *      re-fetch and re-render when an editor changes the content in Kiln.
 *
 * Credentials: prefer a PREVIEW TOKEN — read-only, one document, 15 minutes —
 * minted by your front-end SERVER (`POST /api/content/:type/:id/preview-token`
 * with an editor's key that never leaves the server). Re-mint before it lapses
 * and hand the new one to `KilnBridge.setPreviewToken(t)`; the live socket
 * reconnects with whatever token is current. An editor API key still works but
 * sees every draft until revoked, so keep it out of the browser.
 *
 * Structural note: Kiln renders its own site with native in-context editing;
 * this bridge exists only because Kiln does NOT render an external front end, so
 * that front end must opt in (load this script; render the annotated preview in
 * edit mode). See docs/visual-editing-bridge.md.
 *
 * Usage:
 *   <script src="https://cms.example.com/bridge.js"
 *           data-kiln-host="https://cms.example.com"
 *           data-kiln-preview-token="SFMyNTY…"  // minted server-side, per render
 *           data-kiln-auto></script>
 */
(function () {
  "use strict";

  var TAG_BASE = 0xe0000;
  var TAG_START = 0xe0002;
  var TAG_STOP = 0xe007f;

  // ---- config -------------------------------------------------------------

  function currentScript() {
    return (
      document.currentScript ||
      (function () {
        var s = document.getElementsByTagName("script");
        return s[s.length - 1];
      })()
    );
  }

  var script = currentScript();
  var config = {
    host: attr(script, "data-kiln-host") || origin(script && script.src) || "",
    apiKey: attr(script, "data-kiln-api-key") || null,
    previewToken: attr(script, "data-kiln-preview-token") || null,
  };

  function attr(el, name) {
    return el && el.getAttribute ? el.getAttribute(name) : null;
  }
  function origin(url) {
    try {
      return new URL(url).origin;
    } catch (e) {
      return "";
    }
  }

  // ---- stega decode (mirrors KilnCMS.VisualEditing.Stega) ------------------

  function decodeStega(text) {
    if (!text || text.indexOf(String.fromCodePoint(TAG_START)) === -1) return null;
    var collecting = false;
    var chars = "";
    for (var i = 0; i < text.length; ) {
      var cp = text.codePointAt(i);
      i += cp > 0xffff ? 2 : 1;
      if (!collecting) {
        if (cp === TAG_START) collecting = true;
        continue;
      }
      if (cp === TAG_STOP) break;
      chars += String.fromCharCode(cp - TAG_BASE);
    }
    if (!chars) return null;
    try {
      var b64 = chars.replace(/-/g, "+").replace(/_/g, "/");
      while (b64.length % 4) b64 += "=";
      return JSON.parse(decodeURIComponent(escape(atob(b64))));
    } catch (e) {
      return null;
    }
  }

  // Strip stega so a value can be shown/edited cleanly.
  function clean(text) {
    if (!text) return text;
    var out = "";
    for (var i = 0; i < text.length; ) {
      var cp = text.codePointAt(i);
      var w = cp > 0xffff ? 2 : 1;
      if (cp < TAG_BASE || cp > TAG_BASE + 0x7f) out += text.substr(i, w);
      i += w;
    }
    return out;
  }

  // ---- resolve an element to a Kiln field ---------------------------------

  // Explicit `data-kiln-*` attributes take precedence; otherwise decode stega
  // from the element's own text.
  function resolve(el) {
    if (!el || !el.getAttribute) return null;
    var field = el.getAttribute("data-kiln-field");
    if (field) {
      return {
        type: el.getAttribute("data-kiln-type"),
        id: el.getAttribute("data-kiln-id"),
        slug: el.getAttribute("data-kiln-slug"),
        field: field,
        block: el.getAttribute("data-kiln-block") || null,
        // Locale is part of the document identity (#1104): without it the
        // editor link carries no `locale=` (see `openEditor`).
        locale: el.getAttribute("data-kiln-locale") || null,
        // Prose inside an item list (#3384): the item's position in the
        // field's array and the item key. Carried, not yet acted on: a click
        // opens the block like any other block field.
        item: itemIndex(el.getAttribute("data-kiln-item")),
        key: el.getAttribute("data-kiln-key") || null,
      };
    }
    return decodeStega(el.textContent);
  }

  // `data-kiln-item` as the same integer the stega payload carries, or null.
  function itemIndex(raw) {
    if (raw === null || raw === "" || !/^\d+$/.test(raw)) return null;
    return parseInt(raw, 10);
  }

  // Walk up from a node to the nearest element Kiln can address.
  function editableFrom(node) {
    var el = node && node.nodeType === 3 ? node.parentElement : node;
    while (el && el !== document.body) {
      var payload = resolve(el);
      if (payload && payload.type && payload.slug) return { el: el, payload: payload };
      el = el.parentElement;
    }
    return null;
  }

  // ---- overlay + edit mode ------------------------------------------------

  var enabled = false;
  var overlay = null;
  var updateCallbacks = [];

  function ensureOverlay() {
    if (overlay) return overlay;
    overlay = document.createElement("div");
    overlay.setAttribute("data-kiln-overlay", "");
    var s = overlay.style;
    s.position = "fixed";
    s.zIndex = "2147483000";
    s.pointerEvents = "none";
    s.border = "2px solid #4f46e5";
    s.borderRadius = "4px";
    s.background = "rgba(79,70,229,0.08)";
    s.transition = "all 60ms ease-out";
    s.display = "none";
    document.body.appendChild(overlay);
    return overlay;
  }

  function moveOverlay(el) {
    var o = ensureOverlay();
    var r = el.getBoundingClientRect();
    o.style.display = "block";
    o.style.top = r.top - 2 + "px";
    o.style.left = r.left - 2 + "px";
    o.style.width = r.width + "px";
    o.style.height = r.height + "px";
  }
  function hideOverlay() {
    if (overlay) overlay.style.display = "none";
  }

  function onMove(e) {
    var hit = editableFrom(e.target);
    if (hit) {
      moveOverlay(hit.el);
      document.body.style.cursor = "pointer";
    } else {
      hideOverlay();
      document.body.style.cursor = "";
    }
  }

  function onClick(e) {
    var hit = editableFrom(e.target);
    if (!hit) return;
    e.preventDefault();
    e.stopPropagation();
    openEditor(hit.payload);
  }

  function openEditor(p) {
    if (!config.host) return;
    var base = config.host.replace(/\/$/, "");
    var url;
    if (!p.block && p.field && p.field !== "title" && p.id) {
      // A non-block field (custom_fields / document scalar): the blocks-centric
      // in-context editor has nothing to focus for these, so deep-link the
      // structured editor's field-level ?focus= instead (#442). `title` stays
      // on the in-context editor, which edits it inline natively.
      url =
        base +
        "/editor/content/" +
        encodeURIComponent(p.type) +
        "/" +
        encodeURIComponent(p.id) +
        "?focus=" +
        encodeURIComponent(p.field);
    } else {
      url =
        base +
        "/editor/site/" +
        encodeURIComponent(p.type) +
        "/" +
        encodeURIComponent(p.slug);
      // Locale is part of the document identity (#1104). Absent → the
      // in-context editor opens the slug's one readable variant, whatever its
      // locale (#3370), and refuses to guess when there are several (#2758).
      var qs = [];
      if (p.locale) qs.push("locale=" + encodeURIComponent(p.locale));
      if (p.block) qs.push("focus=" + encodeURIComponent(p.block));
      if (qs.length) url += "?" + qs.join("&");
    }
    // In a Kiln Presentation-style parent frame, hand off via postMessage;
    // otherwise open the editor directly. Target the Kiln host origin (the
    // console that frames us) so the message can't be read by an arbitrary
    // framing site; fall back to "*" only if no host is configured.
    if (window.parent && window.parent !== window) {
      window.parent.postMessage(
        { source: "kiln-bridge", event: "edit", payload: p, url: url },
        origin(config.host) || "*"
      );
    } else {
      window.open(url, "kiln-editor");
    }
  }

  function enable() {
    if (enabled) return api;
    enabled = true;
    document.addEventListener("mousemove", onMove, true);
    document.addEventListener("click", onClick, true);
    document.documentElement.setAttribute("data-kiln-editing", "");
    return api;
  }

  function disable() {
    enabled = false;
    document.removeEventListener("mousemove", onMove, true);
    document.removeEventListener("click", onClick, true);
    document.documentElement.removeAttribute("data-kiln-editing");
    hideOverlay();
    document.body.style.cursor = "";
    return api;
  }

  // ---- live preview push (optional) ---------------------------------------

  // One watched document. The server closes the socket whenever its periodic
  // re-check refuses — an expired preview token, a revoked grant, a document
  // that moved out of reach — so a close is answered by reconnecting with the
  // CURRENT credential (a token handed over by `setPreviewToken` since), backing
  // off while the server keeps refusing and giving up after a few minutes of
  // refusals until the front end supplies a new token or calls `connect` again.
  var socket = null;
  var watching = null; // {type, id} while live push is wanted
  var retryTimer = null;
  var failures = 0;
  var MAX_FAILURES = 8; // 1+2+4+8+16+30+30+30s ≈ 2 minutes of refusals

  function socketUrl(type, id) {
    var base = config.host.replace(/^http/, "ws").replace(/\/$/, "");
    var url = base + "/ws/bridge?type=" + encodeURIComponent(type) + "&id=" + encodeURIComponent(id);
    // The token wins when both are configured: it is the narrower credential,
    // and the server consults only it when it is present.
    if (config.previewToken) url += "&preview_token=" + encodeURIComponent(config.previewToken);
    else if (config.apiKey) url += "&api_key=" + encodeURIComponent(config.apiKey);
    return url;
  }

  function warn(message) {
    if (typeof console !== "undefined" && console.warn) console.warn(message);
  }

  function clearRetry() {
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = null;
  }

  function closeSocket() {
    if (!socket) return;
    var s = socket;
    socket = null;
    s.onclose = null;
    try {
      s.close();
    } catch (e) {
      /* already closed */
    }
  }

  function scheduleReconnect() {
    if (!watching || retryTimer) return;
    if (failures >= MAX_FAILURES) {
      // Reached once per give-up: nothing reopens the socket until the next
      // connect() or setPreviewToken(), which start the count over. A refused
      // handshake is what a dead API key or preview token looks like from
      // here (#2870); the credential itself is never printed.
      warn(
        "KilnBridge: the live preview connection kept being refused or failing; giving up. " +
          "Check the API key or preview token (or whether the CMS was briefly unavailable), " +
          "then call connect() or setPreviewToken()."
      );
      return;
    }
    var delay = Math.min(30000, 1000 * Math.pow(2, failures));
    failures += 1;
    retryTimer = setTimeout(function () {
      retryTimer = null;
      open();
    }, delay);
  }

  function open() {
    if (!watching || !config.host) return;
    closeSocket();
    var s;
    try {
      s = new WebSocket(socketUrl(watching.type, watching.id));
    } catch (e) {
      /* live push is best-effort */
      return;
    }
    socket = s;
    s.onopen = function () {
      failures = 0;
    };
    s.onclose = function () {
      if (socket === s) socket = null;
      scheduleReconnect();
    };
    s.onmessage = function (ev) {
      var msg;
      try {
        msg = JSON.parse(ev.data);
      } catch (e) {
        return;
      }
      if (msg && msg.event === "update") {
        updateCallbacks.forEach(function (cb) {
          try {
            cb(msg);
          } catch (e) {
            /* callback errors are the front end's problem */
          }
        });
      }
    };
  }

  function connect(type, id) {
    if (!config.host || !type || !id) return api;
    watching = { type: type, id: id };
    failures = 0;
    clearRetry();
    open();
    return api;
  }

  function disconnect() {
    watching = null;
    clearRetry();
    closeSocket();
    return api;
  }

  // Hand the bridge a freshly minted token. An open socket keeps running on
  // the old one until the server closes it at that token's expiry, then
  // reconnects with this one; a socket that is already down (refused, backing
  // off, or given up) reconnects now rather than waiting out its backoff.
  function setPreviewToken(token) {
    config.previewToken = token || null;
    if (watching && !socket) {
      failures = 0;
      clearRetry();
      open();
    }
    return api;
  }

  // Fetch the annotated preview JSON for a document (draft-visible with a
  // preview token for it, or with an editor key).
  function fetchPreview(type, slug, locale) {
    var url =
      config.host.replace(/\/$/, "") +
      "/api/visual-editing/" +
      encodeURIComponent(type) +
      "/" +
      encodeURIComponent(slug);
    if (locale) url += "?locale=" + encodeURIComponent(locale);
    var headers = {};
    if (config.previewToken) headers["x-kiln-preview-token"] = config.previewToken;
    else if (config.apiKey) headers["authorization"] = "Bearer " + config.apiKey;
    return fetch(url, { headers: headers, credentials: "omit" }).then(function (r) {
      return r.ok ? r.json() : Promise.reject(r.status);
    });
  }

  // ---- public API ---------------------------------------------------------

  var api = {
    version: "1",
    configure: function (opts) {
      if (opts && opts.host) config.host = opts.host;
      if (opts && opts.apiKey) config.apiKey = opts.apiKey;
      if (opts && opts.previewToken) setPreviewToken(opts.previewToken);
      return api;
    },
    setPreviewToken: setPreviewToken,
    enable: enable,
    disable: disable,
    onUpdate: function (cb) {
      if (typeof cb === "function") updateCallbacks.push(cb);
      return api;
    },
    connect: connect,
    disconnect: disconnect,
    fetchPreview: fetchPreview,
    decode: decodeStega,
    clean: clean,
  };

  // When embedded in the Kiln Presentation console (#355), the parent nudges us
  // to refresh after a Kiln-side save: re-fetch via the registered onUpdate
  // callbacks if the front end wired them, else fall back to a full reload.
  window.addEventListener("message", function (e) {
    // Only trust a refresh from the Kiln console (the host origin that framed
    // us) — an arbitrary framing site must not be able to force reloads. When a
    // host is configured we require the origin to match; otherwise reject.
    var host = origin(config.host);
    if (!host || e.origin !== host) return;
    var d = e.data;
    if (!d || d.source !== "kiln-console" || d.event !== "refresh") return;
    if (updateCallbacks.length) {
      updateCallbacks.forEach(function (cb) {
        try {
          cb({ event: "refresh" });
        } catch (err) {
          /* front end's problem */
        }
      });
    } else {
      window.location.reload();
    }
  });

  window.KilnBridge = api;

  if (script && script.hasAttribute("data-kiln-auto")) {
    if (document.readyState === "loading") {
      document.addEventListener("DOMContentLoaded", enable);
    } else {
      enable();
    }
  }
})();
