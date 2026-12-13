// ==UserScript==
// @name         DI.FM token to local helper
// @namespace    mediastack
// @version      1.0
// @description  Sends the audio_token the DI.FM web player uses to the local helper (scripts/difm-token-listener.py) so the nightly grabber stays logged in.
// @match        https://www.di.fm/*
// @match        https://*.di.fm/*
// @run-at       document-start
// @grant        GM_xmlhttpRequest
// @grant        GM_getValue
// @grant        GM_setValue
// @connect      127.0.0.1
// ==/UserScript==
//
// Install in Tampermonkey or Violentmonkey: create a new script and paste this
// file in. If you change DIFM_TOKEN_PORT in .env, change PORT here to match.
// The token is only ever sent to 127.0.0.1, never anywhere else.
(function () {
  "use strict";
  const PORT = 47213;
  const RE = /[?&]audio_token=([A-Za-z0-9_-]{16,128})/;
  let last = GM_getValue("lastSent", "");

  function offer(url) {
    const m = RE.exec(String(url || ""));
    if (!m || m[1] === last) return;
    const token = m[1];
    GM_xmlhttpRequest({
      method: "POST",
      url: "http://127.0.0.1:" + PORT + "/token",
      headers: { "Content-Type": "application/json" },
      data: JSON.stringify({ token: token }),
      onload: function (r) {
        // Remember it once the helper has seen it, so one token is sent once.
        if (r.status === 200) { last = token; GM_setValue("lastSent", token); }
      },
    });
  }

  const open = XMLHttpRequest.prototype.open;
  XMLHttpRequest.prototype.open = function (method, url) {
    offer(url);
    return open.apply(this, arguments);
  };
  const f = window.fetch;
  if (f) {
    window.fetch = function (input) {
      offer(typeof input === "string" ? input : input && input.url);
      return f.apply(this, arguments);
    };
  }
})();
