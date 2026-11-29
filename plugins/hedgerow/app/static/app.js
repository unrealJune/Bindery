/* Hedgerow's frame-side app. Sandboxed, opaque origin, no network egress: every call to the
   backend goes through the postMessage bridge (docs/PLUGIN-UI.md §4), never fetch/XHR, which
   the frame's `connect-src 'none'` CSP would block anyway.

   The whole point of the plugin is here — dragging chapters into the right order and pinning
   explicit numbers — implemented with the native HTML5 drag-and-drop API and no framework. */

(function () {
  "use strict";

  // ---- the bridge ---------------------------------------------------------

  var pending = new Map();
  var seq = 0;
  var BASE = ""; // '/plugins/hedgerow/ui' — every request path must start under here.

  function request(method, subpath, body) {
    var id = String(++seq);
    var msg = { bindery: 1, type: "request", id: id, method: method, path: BASE + subpath };
    if (body !== undefined) {
      msg.body = typeof body === "string" ? body : JSON.stringify(body);
      msg.contentType = "application/json";
    }
    parent.postMessage(msg, "*");
    return new Promise(function (resolve, reject) {
      pending.set(id, { resolve: resolve, reject: reject });
    });
  }

  function notify(level, message) {
    parent.postMessage({ bindery: 1, type: "notify", level: level, message: message }, "*");
  }

  function json(response) {
    try { return JSON.parse(response.body || "null"); } catch (e) { return null; }
  }

  window.addEventListener("message", function (e) {
    var msg = e.data;
    if (!msg || msg.bindery !== 1) return;
    if (msg.type === "init") { BASE = msg.base || BASE; applyTheme(msg.theme); route(); return; }
    if (msg.type === "theme") { applyTheme(msg.theme); return; }
    var entry = msg.id && pending.get(msg.id);
    if (!entry) return;
    pending.delete(msg.id);
    if (msg.type === "response") entry.resolve(msg); else entry.reject(new Error(msg.message || "bridge error"));
  });

  // Report our height so the host can size the iframe to the content.
  new ResizeObserver(function () {
    parent.postMessage(
      { bindery: 1, type: "resize", height: document.documentElement.scrollHeight }, "*");
  }).observe(document.documentElement);

  parent.postMessage({ bindery: 1, type: "ready" }, "*");

  function applyTheme(theme) {
    document.body.classList.toggle("hg-dark", theme === "dark");
  }

  // ---- tiny DOM helpers (textContent everywhere: no HTML injection) --------

  function el(tag, cls, text) {
    var node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = text;
    return node;
  }

  function clear(node) { while (node.firstChild) node.removeChild(node.firstChild); }

  /* Deleting takes two clicks on one button rather than a dialog. confirm() blocks the whole
     frame, and a sandboxed document that wedges takes the postMessage bridge down with it —
     so the button states what it is about to do, and forgets again if left alone. */
  function dangerButton(label, confirmLabel, onConfirm) {
    var button = el("button", "hg-btn hg-btn-danger", label);
    var armed = false;
    var timer = null;

    function disarm() {
      armed = false;
      button.textContent = label;
      button.classList.remove("armed");
      if (timer) { clearTimeout(timer); timer = null; }
    }

    button.addEventListener("click", function () {
      if (!armed) {
        armed = true;
        button.textContent = confirmLabel;
        button.classList.add("armed");
        timer = setTimeout(disarm, 5000);
        return;
      }
      disarm();
      onConfirm();
    });

    button.addEventListener("blur", disarm);
    return button;
  }

  var app = document.getElementById("app");
  var selectedWork = null;
  // Whether this person may change the shared order. The backend says so in /api/state and
  // enforces it, as does Bindery; this only decides whether to offer the controls.
  var canEdit = false;

  // ---- routing ------------------------------------------------------------

  function route() {
    if (location.pathname.replace(/\/+$/, "").endsWith("/sources")) renderSources();
    else renderChapters();
  }

  // ---- chapters view ------------------------------------------------------

  function renderChapters() {
    request("GET", "/api/state").then(function (r) {
      var state = json(r) || {};
      var works = state.works || [];
      canEdit = state.canEdit === true;
      clear(app);
      if (!works.length) {
        app.appendChild(emptyCard("Nothing ingested yet. Paste a Royal Road URL into Bindery, "
          + "or post one in a watched Discord channel, to begin."));
        return;
      }
      if (selectedWork == null || !works.some(function (w) { return w.id === selectedWork; })) {
        selectedWork = works[0].id;
      }
      app.appendChild(chapterHeader(works));
      showRefreshStatus(works);
      var listHost = el("div");
      listHost.id = "hg-chapters";
      app.appendChild(listHost);
      loadChapters();
    });
  }

  function chapterHeader(works) {
    var card = el("div", "hg-card");
    var row = el("div", "hg-row hg-spread");
    row.appendChild(el("h1", null, "Chapters"));
    var right = el("div", "hg-row");
    if (works.length > 1) {
      var select = el("select", "hg-select");
      works.forEach(function (w) {
        var opt = el("option", null, w.title || ("Work " + w.id));
        opt.value = String(w.id);
        if (w.id === selectedWork) opt.selected = true;
        select.appendChild(opt);
      });
      select.addEventListener("change", function () {
        selectedWork = Number(select.value);
        showRefreshStatus(works);
        loadChapters();
      });
      right.appendChild(select);
    }
    right.appendChild(refreshButton(works));
    if (canEdit) {
      var reset = el("button", "hg-btn", "Clear overrides");
      reset.addEventListener("click", function () {
        request("POST", "/api/reset", { work: selectedWork }).then(function () {
          notify("info", "Manual ordering cleared.");
          loadChapters();
        });
      });
      right.appendChild(reset);
    }
    row.appendChild(right);
    card.appendChild(row);
    card.appendChild(el("p", "hg-muted", canEdit
      ? "Drag to reorder. Set a number to pin a chapter explicitly; both override the "
        + "automatic arc.part ordering."
      : "The order every copy of this book is built in. An admin can change it."));
    var status = el("p", "hg-muted hg-refresh-status");
    status.id = "hg-refresh-status";
    card.appendChild(status);
    return card;
  }

  /* Asks Bindery to rebuild the book with whatever Hedgerow holds now (protocol 3.7). The
     bot does this by itself when an EPUB lands; this is for when that hint never arrived or
     was turned down — and the answer is shown, because it says which of those it was. */
  function refreshButton(works) {
    var button = el("button", "hg-btn", "Update book in Bindery");
    button.addEventListener("click", function () {
      button.disabled = true;
      request("POST", "/api/refresh", { work: selectedWork }).then(function (r) {
        var result = json(r) || {};
        var message = result.message || "no answer";
        notify(result.ok ? "info" : "warn", result.ok
          ? "Bindery queued an update; the book rebuilds with these chapters."
          : "Bindery did not queue an update: " + message);
        var work = works.find(function (w) { return w.id === selectedWork; });
        if (work) work.lastNotify = { accepted: !!result.ok, message: message, at: Date.now() / 1000 };
        showRefreshStatus(works);
      }, function () {
        notify("error", "Could not reach Hedgerow.");
      }).then(function () { button.disabled = false; });
    });
    return button;
  }

  function showRefreshStatus(works) {
    var status = document.getElementById("hg-refresh-status");
    if (!status) return;
    var work = works.find(function (w) { return w.id === selectedWork; });
    var last = work && work.lastNotify;
    if (work && !work.filed) {
      status.textContent = "Bindery hasn't filed this work with Hedgerow's chapters yet, so "
        + "there is no book to update. Download or refresh it from Bindery once.";
    } else if (last) {
      status.textContent = "Last update request (" + new Date(last.at * 1000).toLocaleString()
        + "): " + (last.accepted ? "queued." : "not queued — " + last.message + ".");
    } else {
      status.textContent = "";
    }
  }

  function loadChapters() {
    request("GET", "/api/chapters?work=" + encodeURIComponent(selectedWork)).then(function (r) {
      var data = json(r) || {};
      var host = document.getElementById("hg-chapters");
      if (!host) return;
      clear(host);
      var chapters = data.chapters || [];
      if (!chapters.length) {
        host.appendChild(emptyCard("This work has no chapters yet."));
        return;
      }
      var list = el("ul", "hg-list");
      chapters.forEach(function (ch) { list.appendChild(chapterRow(ch)); });
      if (canEdit) wireDragAndDrop(list);
      host.appendChild(list);
    });
  }

  function chapterRow(ch) {
    var li = el("li", canEdit ? "hg-chapter" : "hg-chapter hg-readonly");
    li.dataset.id = String(ch.id);

    if (canEdit) {
      li.setAttribute("draggable", "true");
      li.appendChild(el("span", "hg-handle", "\u2630")); // ☰ drag handle
    }

    var mid = el("div");
    mid.appendChild(el("div", "hg-title", ch.title || "Untitled"));
    // "base" is the book Bindery fetched through another plugin; "royalroad" is what the old
    // built-in scrape ingested before Hedgerow became a supplement.
    var SOURCES = { discord: ["discord", "Discord EPUB"], base: ["rr", "Downloaded"], royalroad: ["rr", "Royal Road"] };
    var source = SOURCES[ch.source] || ["rr", ch.source || "Unknown"];
    var badge = el("span", "hg-badge " + source[0], source[1]);
    mid.appendChild(badge);
    li.appendChild(mid);

    li.appendChild(el("span", "hg-num", ch.number != null ? ch.number : "\u2014"));

    if (!canEdit) return li;

    var pin = el("input", "hg-pin");
    pin.type = "number";
    pin.step = "0.1";
    pin.placeholder = "pin #";
    if (ch.pinned != null) pin.value = String(ch.pinned);
    pin.addEventListener("change", function () {
      var value = pin.value.trim();
      request("POST", "/api/pin",
        { work: selectedWork, chapter: ch.id, number: value === "" ? null : Number(value) })
        .then(function () { notify("info", "Pin updated."); loadChapters(); });
    });
    // The handle drags, not the number field.
    pin.addEventListener("mousedown", function (e) { e.stopPropagation(); });
    li.appendChild(pin);
    return li;
  }

  // ---- drag and drop ------------------------------------------------------

  function wireDragAndDrop(list) {
    var dragging = null;

    list.addEventListener("dragstart", function (e) {
      dragging = e.target.closest(".hg-chapter");
      if (dragging) dragging.classList.add("dragging");
    });

    list.addEventListener("dragend", function () {
      if (dragging) dragging.classList.remove("dragging");
      Array.prototype.forEach.call(list.children, function (c) { c.classList.remove("drop-target"); });
      dragging = null;
      commitOrder(list);
    });

    list.addEventListener("dragover", function (e) {
      e.preventDefault();
      var over = e.target.closest(".hg-chapter");
      if (!over || over === dragging) return;
      var rect = over.getBoundingClientRect();
      var after = (e.clientY - rect.top) > rect.height / 2;
      list.insertBefore(dragging, after ? over.nextSibling : over);
    });
  }

  function commitOrder(list) {
    var order = Array.prototype.map.call(list.children, function (c) { return Number(c.dataset.id); });
    request("POST", "/api/order", { work: selectedWork, order: order }).then(function () {
      notify("info", "Order saved.");
    });
  }

  // ---- sources view -------------------------------------------------------

  function renderSources() {
    request("GET", "/api/state").then(function (r) {
      var state = json(r) || {};
      clear(app);
      app.appendChild(el("h1", null, "Sources"));

      var bot = state.bot || {};
      var botCard = el("div", "hg-card");
      var row = el("div", "hg-row hg-spread");
      row.appendChild(el("h2", null, "Discord bot"));
      var badge = el("span", "hg-badge state-" + (bot.status || "disabled"), bot.status || "disabled");
      row.appendChild(badge);
      botCard.appendChild(row);
      botCard.appendChild(el("p", "hg-muted", bot.detail || ""));
      if (bot.channels && bot.channels.length) {
        botCard.appendChild(el("p", "hg-muted", "Watching channels: " + bot.channels.join(", ")));
      }
      app.appendChild(botCard);

      var works = state.works || [];
      var bindings = state.bindings || [];
      var wcard = el("div", "hg-card");
      wcard.appendChild(el("h2", null, "Works"));
      if (!works.length) {
        wcard.appendChild(el("p", "hg-muted", "No works yet."));
      } else {
        works.forEach(function (w) { wcard.appendChild(workEntry(w)); });
      }
      app.appendChild(wcard);

      var bcard = el("div", "hg-card");
      bcard.appendChild(el("h2", null, "Channel bindings"));
      if (!bindings.length) {
        bcard.appendChild(el("p", "hg-muted", "No channel is bound to a work yet."));
      } else {
        bindings.forEach(function (b) { bcard.appendChild(bindingEntry(b)); });
      }
      app.appendChild(bcard);
    });
  }

  function workEntry(w) {
    var entry = el("div", "hg-entry");
    var dl = el("dl", "hg-defn");
    addDef(dl, "Title", w.title || "Untitled");
    addDef(dl, "Chapters", String(w.chapters));
    if (w.source_url) addDef(dl, "Royal Road", w.source_url);
    if (w.hedgerow_url) addDef(dl, "Hedgerow", w.hedgerow_url);
    if (w.bindery_url) addDef(dl, "Filed in Bindery as", w.bindery_url);
    (w.urls || []).forEach(function (url) { addDef(dl, "Also known as", url); });
    entry.appendChild(dl);

    entry.appendChild(dangerButton("Forget work", "Delete " + w.chapters + " chapter(s)?", function () {
      request("POST", "/api/work/delete", { work: w.id }).then(function () {
        // Only what Hedgerow tracks. A book already filed in Bindery stays filed, and
        // saying so here saves someone going to look for it.
        notify("info", "Forgot " + (w.title || ("work " + w.id))
          + ". Books already filed in the library are untouched.");
        if (selectedWork === w.id) selectedWork = null;
        renderSources();
      });
    }));

    return entry;
  }

  function bindingEntry(b) {
    var entry = el("div", "hg-entry");
    entry.appendChild(el("p", "hg-muted",
      "Channel " + b.channel_id + " \u2192 " + (b.title || ("work " + b.work_id))));

    entry.appendChild(dangerButton("Unbind channel", "Stop watching?", function () {
      request("POST", "/api/binding/delete", { channel: b.channel_id }).then(function () {
        notify("info", "Channel " + b.channel_id + " unbound. Chapters it already supplied stay.");
        renderSources();
      });
    }));

    return entry;
  }

  function addDef(dl, term, value) {
    dl.appendChild(el("dt", null, term));
    dl.appendChild(el("dd", null, value));
  }

  function emptyCard(text) {
    var card = el("div", "hg-card hg-empty hg-muted");
    card.textContent = text;
    return card;
  }
})();
