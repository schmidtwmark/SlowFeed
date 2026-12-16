// Popup controller for Slowfeed Blocker + Cookie/Session Sync.
// Works identically in iOS Safari, macOS Safari, and Chrome (MV3).
(function () {
  "use strict";

  var DEFAULTS = {
    enabled: true,
    slowfeedUrl: "https://slowfeed-production.up.railway.app",
    slowfeedSession: "",
    shelfsyncUrl: "https://books.tailddd30a.ts.net",
    goodreadsShelf: "to-read",
    customUrl: "",
  };

  var api = (typeof browser !== "undefined" && browser.storage) ? browser
          : (typeof chrome !== "undefined" && chrome.storage) ? chrome
          : null;
  if (!api) return;

  // Wrap WebExtension APIs so both Promise-returning (Safari/MV3) and
  // callback-only methods resolve cleanly.
  function callExt(namespace, method, arg) {
    return new Promise(function (resolve, reject) {
      if (!namespace || typeof namespace[method] !== "function") {
        return reject(new Error("Browser API unavailable: " + method));
      }
      var settled = false;
      function done(val) {
        if (settled) return;
        settled = true;
        var err = api.runtime && api.runtime.lastError;
        if (err) reject(new Error(err.message || String(err)));
        else resolve(val);
      }
      try {
        var ret = arg !== undefined
          ? namespace[method](arg, done)
          : namespace[method](done);
        if (ret && typeof ret.then === "function") {
          ret.then(
            function (val) {
              if (!settled) {
                settled = true;
                resolve(val);
              }
            },
            function (err) {
              if (!settled) {
                settled = true;
                reject(err);
              }
            }
          );
        }
      } catch (e) {
        // Some strict Promise-only implementations throw if passed a callback
        try {
          var ret2 = arg !== undefined ? namespace[method](arg) : namespace[method]();
          if (ret2 && typeof ret2.then === "function") {
            ret2.then(resolve, reject);
          } else {
            resolve(ret2);
          }
        } catch (e2) {
          reject(e2);
        }
      }
    });
  }

  // DOM refs
  var enabledBox = document.getElementById("enabled");
  var tabInfoEl = document.getElementById("tabInfo");
  var targetSelect = document.getElementById("targetSelect");
  var customUrlWrap = document.getElementById("customUrlWrap");
  var customUrlInput = document.getElementById("customUrl");
  var syncBtn = document.getElementById("syncBtn");
  var copyCookiesBtn = document.getElementById("copyCookiesBtn");
  var grSecondaryRow = document.getElementById("grSecondaryRow");
  var grOpenShelfBtn = document.getElementById("grOpenShelfBtn");
  var grPushPageBtn = document.getElementById("grPushPageBtn");
  var statusBox = document.getElementById("statusBox");
  var slowfeedUrlInput = document.getElementById("slowfeedUrl");
  var slowfeedSessionInput = document.getElementById("slowfeedSession");
  var shelfsyncUrlInput = document.getElementById("shelfsyncUrl");
  var goodreadsShelfInput = document.getElementById("goodreadsShelf");
  var saveSettingsBtn = document.getElementById("saveSettingsBtn");

  var activeTab = null;

  function setStatus(kind, message, htmlExtra) {
    statusBox.className = "status show " + kind;
    statusBox.textContent = message;
    if (htmlExtra) {
      var span = document.createElement("div");
      span.style.marginTop = "4px";
      span.innerHTML = htmlExtra;
      statusBox.appendChild(span);
    }
  }

  function clearStatus() {
    statusBox.className = "status";
    statusBox.textContent = "";
  }

  function trimSlash(url) {
    return String(url || "").trim().replace(/\/+$/, "");
  }

  function getSettingsFromInputs() {
    return {
      slowfeedUrl: trimSlash(slowfeedUrlInput.value) || DEFAULTS.slowfeedUrl,
      slowfeedSession: String(slowfeedSessionInput.value || "").trim(),
      shelfsyncUrl: trimSlash(shelfsyncUrlInput.value) || DEFAULTS.shelfsyncUrl,
      goodreadsShelf: String(goodreadsShelfInput.value || "").trim() || DEFAULTS.goodreadsShelf,
      customUrl: String(customUrlInput.value || "").trim(),
    };
  }

  function rootDomainFromHostname(hostname) {
    var parts = String(hostname || "").toLowerCase().split(".").filter(Boolean);
    if (parts.length <= 2) return parts.join(".");
    return parts.slice(-2).join(".");
  }

  function updateTargetUI() {
    var target = targetSelect.value;
    customUrlWrap.classList.toggle("hidden", target !== "custom_current");
    grSecondaryRow.classList.toggle("hidden", target !== "goodreads_shelfsync");

    if (target === "goodreads_shelfsync") {
      syncBtn.textContent = "Send Goodreads Cookies";
    } else if (target === "youtube_slowfeed") {
      syncBtn.textContent = "Send YouTube Cookies";
    } else if (target === "reddit_slowfeed") {
      syncBtn.textContent = "Send Reddit Cookies";
    } else {
      syncBtn.textContent = "Send Cookies";
    }
  }

  // Extract all cookies (including HttpOnly) for a domain and build a Cookie header string.
  async function extractCookiesForDomain(domain, urlHint) {
    if (!api.cookies) {
      throw new Error("Cookie permission not granted in Safari. Enable this extension for this site.");
    }
    var list = [];
    try {
      list = await callExt(api.cookies, "getAll", { domain: domain });
    } catch (e) {
      if (urlHint) {
        list = await callExt(api.cookies, "getAll", { url: urlHint });
      } else {
        throw e;
      }
    }
    if ((!list || list.length === 0) && urlHint) {
      try {
        list = await callExt(api.cookies, "getAll", { url: urlHint });
      } catch (_) {}
    }
    list = list || [];

    // Deduplicate by cookie name, preferring root/www host cookies over deep paths
    var map = Object.create(null);
    var order = [];
    list.forEach(function (c) {
      if (!c || !c.name) return;
      var existing = map[c.name];
      if (!existing) {
        order.push(c.name);
        map[c.name] = c;
      } else if ((c.path === "/" && existing.path !== "/") || (c.httpOnly && !existing.httpOnly)) {
        map[c.name] = c;
      }
    });

    var header = order.map(function (name) {
      return name + "=" + map[name].value;
    }).join("; ");

    return {
      cookies: list,
      names: order,
      header: header,
      count: order.length,
    };
  }

  async function resolveSlowfeedSessionId(slowfeedUrl, manualSession) {
    if (manualSession) return manualSession;
    try {
      var list = await callExt(api.cookies, "getAll", { url: slowfeedUrl });
      for (var i = 0; i < (list || []).length; i++) {
        if (list[i].name === "slowfeed_session" && list[i].value) {
          return list[i].value;
        }
      }
    } catch (_) {}
    return "";
  }

  async function sendToSlowfeed(sourceKey, domain, urlHint, settings) {
    var extracted = await extractCookiesForDomain(domain, urlHint);
    if (!extracted.header) {
      throw new Error("No cookies found for " + domain + ". Open " + domain + " in Safari, make sure you're signed in, and allow this extension on the site.");
    }

    var warnNote = "";
    if (sourceKey === "youtube_cookies") {
      if (extracted.names.indexOf("__Secure-1PSIDRTS") !== -1 || extracted.names.indexOf("__Secure-3PSIDRTS") !== -1) {
        warnNote = " Note: Chrome DBSC cookie detected (expires in ~10m; Safari Private Window cookies last much longer).";
      }
      if (extracted.names.indexOf("SAPISID") === -1 && extracted.names.indexOf("__Secure-3PAPISID") === -1) {
        warnNote += " Warning: YouTube auth cookies (SAPISID) weren't found — make sure you're signed into YouTube.";
      }
    } else if (sourceKey === "reddit_cookies") {
      if (extracted.names.indexOf("reddit_session") === -1 && extracted.names.indexOf("token_v2") === -1) {
        warnNote = " Warning: reddit_session / token_v2 not found — make sure you're signed into Reddit.";
      }
    }

    var sessionId = await resolveSlowfeedSessionId(settings.slowfeedUrl, settings.slowfeedSession);
    var headers = { "Content-Type": "application/json" };
    if (sessionId) {
      headers["X-Session-Id"] = sessionId;
    }

    var payload = {};
    payload[sourceKey] = extracted.header;

    var resp = await fetch(settings.slowfeedUrl + "/api/config", {
      method: "POST",
      headers: headers,
      credentials: "include",
      body: JSON.stringify(payload),
    });

    if (resp.status === 401) {
      var loginLink = '<a href="' + settings.slowfeedUrl + '" target="_blank" rel="noopener">Open Slowfeed to sign in</a>, then retry (or paste X-Session-Id under Endpoints).';
      setStatus("err", "Slowfeed returned 401 Unauthorized.", loginLink);
      return;
    }
    if (!resp.ok) {
      var errTxt = "";
      try {
        var j = await resp.json();
        errTxt = j.error || j.detail || "";
      } catch (_) {}
      throw new Error("Slowfeed returned HTTP " + resp.status + (errTxt ? ": " + errTxt : ""));
    }

    var label = sourceKey === "youtube_cookies" ? "YouTube" : "Reddit";
    setStatus(
      warnNote ? "warn" : "ok",
      "Sent " + extracted.count + " " + label + " cookies to Slowfeed!" + warnNote
    );
  }

  // Captures the ALREADY-RENDERED DOM strictly from a Goodreads /review/list shelf tab
  // (never from the Goodreads home/friends feed). Used only if the user explicitly clicks
  // "Push Open Shelf" as a fallback when Goodreads AWS WAF blocks server-side fetching.
  function captureGoodreadsShelfDom() {
    var href = String(window.location.href || "");
    var path = String(window.location.pathname || "");
    if (href.indexOf("/user/sign_in") !== -1 || href.indexOf("/ap/signin") !== -1) {
      return { error: "Sign into goodreads.com in Safari first, then open your Want-To-Read shelf." };
    }
    if (path.indexOf("/review/list") !== 0) {
      return {
        error: "You are not on your Goodreads Want-To-Read shelf (current page: " + (path || "/") + "). Tap 'Open My Shelf (100/page)' first so friends' home-feed books aren't imported."
      };
    }
    var tableRows = document.querySelectorAll("tr.bookalike").length;
    var bookLinks = document.querySelectorAll('a[href*="/book/show/"]').length;
    if (tableRows === 0 && bookLinks === 0) {
      return {
        error: "No books found on this shelf page yet. Wait for it to finish loading, then try again."
      };
    }
    return {
      url: href,
      html: document.documentElement.outerHTML,
      tableRows: tableRows,
      bookLinks: bookLinks,
    };
  }

  async function openGoodreadsFullShelf() {
    clearStatus();
    var settings = getSettingsFromInputs();
    callExt(api.storage.local, "set", settings).catch(function () {});
    var shelfUrl = "https://www.goodreads.com/review/list?shelf=" +
      encodeURIComponent(settings.goodreadsShelf) +
      "&per_page=100&view=table&sort=date_added&order=d&utf8=%E2%9C%93";
    try {
      if (activeTab && activeTab.id && api.tabs && typeof api.tabs.update === "function") {
        await callExt(api.tabs, "update", { url: shelfUrl });
        setStatus("ok", "Opening your Goodreads shelf (100/page). Once loaded, tap 'Push Open Shelf' if needed.");
      } else if (api.tabs && typeof api.tabs.create === "function") {
        await callExt(api.tabs, "create", { url: shelfUrl });
      }
    } catch (err) {
      setStatus("err", err && err.message ? err.message : String(err));
    }
  }

  async function sendGoodreadsToShelfSync(settings, pushOpenShelf) {
    var extracted = await extractCookiesForDomain("goodreads.com", "https://www.goodreads.com/");

    // Optional explicit fallback: push rendered /review/list shelf HTML directly from Safari
    if (pushOpenShelf) {
      var onGoodreadsTab = Boolean(activeTab && activeTab.id && activeTab.url && /goodreads\.com/i.test(activeTab.url));
      if (!onGoodreadsTab || !api.scripting || typeof api.scripting.executeScript !== "function") {
        throw new Error("Open your Goodreads Want-To-Read shelf (/review/list) in Safari first (tap 'Open My Shelf (100/page)').");
      }
      setStatus("warn", "Reading rendered Goodreads shelf from Safari tab…");
      var results = await callExt(api.scripting, "executeScript", {
        target: { tabId: activeTab.id },
        func: captureGoodreadsShelfDom,
      });
      var captured = results && results[0] ? results[0].result : null;
      if (!captured) {
        throw new Error("Could not read the Goodreads tab. Allow Slowfeed Blocker on goodreads.com in Safari Settings.");
      }
      if (captured.error) {
        throw new Error(captured.error);
      }

      setStatus("warn", "Pushing Goodreads shelf to ShelfSync…");
      var pushResp = await fetch(settings.shelfsyncUrl + "/api/settings/goodreads/push", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          pages: [captured.html],
          cookie_input: extracted.header || null,
          shelf: settings.goodreadsShelf,
          sync_now: true,
        }),
      });
      var pushData = await pushResp.json().catch(function () { return {}; });
      if (!pushResp.ok) {
        throw new Error(pushData.detail || ("ShelfSync returned HTTP " + pushResp.status));
      }
      var total = pushData.summary ? pushData.summary.total : 0;
      var cookieNote = extracted.count > 0 ? " + " + extracted.count + " cookies" : "";
      if (pushData.partial_merge) {
        var totalHint = pushData.total_shelf_count ? " of ~" + pushData.total_shelf_count : "";
        setStatus(
          "ok",
          "Merged " + total + " books" + totalHint + cookieNote + " into ShelfSync (older books kept)!"
        );
      } else {
        setStatus("ok", "Synced " + total + " Goodreads books" + cookieNote + " to ShelfSync! Refreshing Libby & prices.");
      }
      return;
    }

    // Primary path: send ONLY Goodreads cookies to ShelfSync so ShelfSync fetches your Want-To-Read shelf
    if (!extracted.header) {
      throw new Error("No Goodreads cookies found. Open goodreads.com in Safari, sign in, and allow this extension.");
    }
    setStatus("warn", "Sending " + extracted.count + " Goodreads cookies to ShelfSync…");
    var resp = await fetch(settings.shelfsyncUrl + "/api/settings/goodreads", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        cookie_input: extracted.header,
        shelf: settings.goodreadsShelf,
        sync_now: true,
        allow_unverified: true,
      }),
    });
    var data = await resp.json().catch(function () { return {}; });
    if (!resp.ok) {
      throw new Error(data.detail || ("ShelfSync returned HTTP " + resp.status));
    }
    if (data.waf_warning) {
      setStatus(
        "warn",
        "Saved " + extracted.count + " Goodreads cookies, but Goodreads served an AWS WAF challenge (HTTP 202) to ShelfSync's server. Tap 'Open My Shelf (100/page)' then 'Push Open Shelf' to sync your shelf directly from Safari."
      );
    } else {
      var who = (data.connection && data.connection.user_name) ? " (" + data.connection.user_name + ")" : "";
      setStatus("ok", "Sent " + extracted.count + " Goodreads cookies to ShelfSync" + who + "! Syncing your Want-To-Read shelf now.");
    }
  }

  async function sendCustomCookies(settings) {
    if (!activeTab || !activeTab.url || !/^https?:/i.test(activeTab.url)) {
      throw new Error("Open an http/https webpage first.");
    }
    if (!settings.customUrl) {
      throw new Error("Enter a Custom POST URL first.");
    }
    var host = new URL(activeTab.url).hostname;
    var domain = rootDomainFromHostname(host);
    var extracted = await extractCookiesForDomain(domain, activeTab.url);
    if (!extracted.header) {
      throw new Error("No cookies found for " + domain + ".");
    }
    var resp = await fetch(settings.customUrl, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        domain: domain,
        url: activeTab.url,
        cookie: extracted.header,
        cookie_input: extracted.header,
      }),
    });
    if (!resp.ok) {
      throw new Error("Endpoint returned HTTP " + resp.status);
    }
    setStatus("ok", "Sent " + extracted.count + " cookies for " + domain + " to custom endpoint.");
  }

  async function runSync(pushOpenShelf) {
    clearStatus();
    var settings = getSettingsFromInputs();
    // Auto-persist edited endpoints
    callExt(api.storage.local, "set", settings).catch(function () {});

    syncBtn.disabled = true;
    grPushPageBtn.disabled = true;
    copyCookiesBtn.disabled = true;
    try {
      var target = targetSelect.value;
      if (target === "goodreads_shelfsync") {
        await sendGoodreadsToShelfSync(settings, Boolean(pushOpenShelf));
      } else if (target === "youtube_slowfeed") {
        await sendToSlowfeed("youtube_cookies", "youtube.com", "https://www.youtube.com/", settings);
      } else if (target === "reddit_slowfeed") {
        await sendToSlowfeed("reddit_cookies", "reddit.com", "https://www.reddit.com/", settings);
      } else {
        await sendCustomCookies(settings);
      }
    } catch (err) {
      setStatus("err", err && err.message ? err.message : String(err));
    } finally {
      syncBtn.disabled = false;
      grPushPageBtn.disabled = false;
      copyCookiesBtn.disabled = false;
    }
  }

  async function copyCurrentTargetCookies() {
    clearStatus();
    try {
      var target = targetSelect.value;
      var domain = "";
      var urlHint = "";
      if (target === "goodreads_shelfsync") {
        domain = "goodreads.com";
        urlHint = "https://www.goodreads.com/";
      } else if (target === "youtube_slowfeed") {
        domain = "youtube.com";
        urlHint = "https://www.youtube.com/";
      } else if (target === "reddit_slowfeed") {
        domain = "reddit.com";
        urlHint = "https://www.reddit.com/";
      } else if (activeTab && activeTab.url && /^https?:/i.test(activeTab.url)) {
        domain = rootDomainFromHostname(new URL(activeTab.url).hostname);
        urlHint = activeTab.url;
      } else {
        throw new Error("Open an http/https webpage to copy cookies.");
      }

      var extracted = await extractCookiesForDomain(domain, urlHint);
      if (!extracted.header) {
        throw new Error("No cookies found for " + domain + ".");
      }
      await navigator.clipboard.writeText(extracted.header);
      setStatus("ok", "Copied " + extracted.count + " cookies for " + domain + " to clipboard.");
    } catch (err) {
      setStatus("err", err && err.message ? err.message : String(err));
    }
  }

  // Initialize popup
  async function init() {
    try {
      var saved = await callExt(api.storage.local, "get", Object.keys(DEFAULTS));
      enabledBox.checked = saved.enabled !== false;
      slowfeedUrlInput.value = saved.slowfeedUrl || DEFAULTS.slowfeedUrl;
      slowfeedSessionInput.value = saved.slowfeedSession || "";
      shelfsyncUrlInput.value = saved.shelfsyncUrl || DEFAULTS.shelfsyncUrl;
      goodreadsShelfInput.value = saved.goodreadsShelf || DEFAULTS.goodreadsShelf;
      customUrlInput.value = saved.customUrl || "";
    } catch (_) {}

    enabledBox.addEventListener("change", function () {
      callExt(api.storage.local, "set", { enabled: enabledBox.checked }).catch(function () {});
    });

    try {
      var tabs = await callExt(api.tabs, "query", { active: true, currentWindow: true });
      activeTab = (tabs && tabs[0]) || null;
    } catch (_) {
      activeTab = null;
    }

    if (activeTab && activeTab.url && /^https?:/i.test(activeTab.url)) {
      var host = new URL(activeTab.url).hostname.toLowerCase();
      tabInfoEl.textContent = "Current tab: " + host;
      if (host.indexOf("goodreads.com") !== -1) {
        targetSelect.value = "goodreads_shelfsync";
      } else if (host.indexOf("youtube.com") !== -1) {
        targetSelect.value = "youtube_slowfeed";
      } else if (host.indexOf("reddit.com") !== -1) {
        targetSelect.value = "reddit_slowfeed";
      }
    } else {
      tabInfoEl.textContent = "Pick a site below to sync cookies:";
    }
    updateTargetUI();

    targetSelect.addEventListener("change", function () {
      clearStatus();
      updateTargetUI();
    });
    syncBtn.addEventListener("click", function () { runSync(false); });
    grOpenShelfBtn.addEventListener("click", openGoodreadsFullShelf);
    grPushPageBtn.addEventListener("click", function () { runSync(true); });
    copyCookiesBtn.addEventListener("click", copyCurrentTargetCookies);
    saveSettingsBtn.addEventListener("click", function () {
      var settings = getSettingsFromInputs();
      callExt(api.storage.local, "set", settings)
        .then(function () { setStatus("ok", "Endpoints saved."); })
        .catch(function (err) { setStatus("err", err.message || String(err)); });
    });
  }

  init();
})();
