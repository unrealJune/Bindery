// Bindery reader: pagination, gestures, and the position the app stores.
//
// This is the Android reader's script (clients/android/.../assets/reader/reader.js) with
// what a Mac and an iPad keyboard need added: the wheel, the arrow keys, and text scale
// done in CSS, and what WebKit and this app's selecting need. Keep the rest in step; the host interface is the same on both.
//
// One chapter (spine item) is one document. Paginated, the chapter is a single CSS column
// the width of the screen and its remaining columns sit off to the right; a page is a
// window onto one of them, and turning slides one page over another (see below). The app is told about progress as a fraction of
// the chapter, never as a page number — pages depend on this screen and this font.
(function () {
  'use strict';

  var host = window.BinderyHost;
  if (!host || window.Bindery) return;

  var root = document.documentElement;
  var init = JSON.parse(host.initial());
  var settings = init.settings;

  var page = 0;
  var pages = 1;
  var width = 0;
  // Where the reader should be, as a fraction of the chapter. Layout changes (a rotation,
  // a font size, an image arriving) re-place the page from this, so it only changes when
  // the reader moves.
  var target = init.progression;
  var anchor = init.anchor || null;
  // Or a highlight, by id: kept in view across layout changes the way an anchor is.
  var markAnchor = init.mark || null;
  var ready = false;
  var lastDrag = 0;
  // Highlights are painted on both sheets (below), the one being read first.
  var marks = window.BinderyMarks.attach(function () {
    if (!sheets.length) return [];
    if (!paged()) return [flowOf(sheets[top])]; // the other sheet is not on the page at all
    return (sheets.length > 1 ? [sheets[top], sheets[1 - top]] : [sheets[0]]).map(flowOf);
  });

  // While text is selected, a paged chapter is laid out as a scroll (see `unroll`).
  var unrolled = false;
  // The page on show is a neighbour, there to be photographed (see `peek`), not `page`.
  var peeked = false;

  function paged() { return !!settings.paged && !unrolled; }

  function applyMode() {
    root.classList.toggle('b-paged', paged());
    root.classList.toggle('b-scroll', !paged());
    root.classList.toggle('b-unrolled', unrolled);
  }

  function applySettings(next) {
    settings = next;
    applyMode();
    root.classList.toggle('b-font', !!next.font);
    root.classList.toggle('b-lh', next.lineHeight > 0);
    root.classList.toggle('b-justify', !!next.justify);
    root.classList.toggle('b-hyphens', !!next.hyphenate);
    root.classList.toggle('b-bold', !!next.bold);
    root.classList.toggle('b-letter', next.letterSpacing != null);
    root.classList.toggle('b-word', next.wordSpacing != null);
    root.classList.toggle('b-para', next.paragraphSpacing != null);
    root.classList.toggle('b-indent', next.paragraphIndent != null);

    var style = root.style;
    style.setProperty('--b-bg', next.bg);
    style.setProperty('--b-fg', next.fg);
    style.setProperty('--b-link', next.link);
    style.setProperty('--b-selection', next.selection);
    style.setProperty('--b-margin', next.margin + 'px');
    style.setProperty('--b-top', next.top + 'px');
    style.setProperty('--b-bottom', next.bottom + 'px');
    style.setProperty('--b-font', next.font || 'inherit');
    style.setProperty('--b-lh', next.lineHeight > 0 ? String(next.lineHeight) : 'normal');
    style.setProperty('--b-letter', (next.letterSpacing || 0) + 'em');
    style.setProperty('--b-word', (next.wordSpacing || 0) + 'em');
    style.setProperty('--b-para', (next.paragraphSpacing || 0) + 'em');
    style.setProperty('--b-indent', (next.paragraphIndent || 0) + 'em');
    // iOS scales text here; on the Mac the app zooms the page instead and sends 100.
    style.setProperty('-webkit-text-size-adjust', (next.scale || 100) + '%', 'important');
    style.setProperty('text-size-adjust', (next.scale || 100) + '%', 'important');
  }

  applySettings(settings);

  function sameLayout(a, b) {
    function rest(all) {
      return JSON.stringify(Object.keys(all).sort().filter(function (key) { return key !== 'curl'; })
        .map(function (key) { return [key, all[key]]; }));
    }
    return rest(a) === rest(b);
  }

  // ------------------------------------------------------------ paginated layout
  //
  // The chapter is held twice, as two sheets one over the other. Each sheet is a window the
  // size of the screen onto the chapter's columns, and can show any page of it. At rest the
  // top sheet shows this page and the one beneath shows the next; turning forward slides the
  // top sheet off to the left, and turning back slides the previous page in over this one.
  // One copy of the text cannot be in two places, which is why there are two.

  var sheets = [];
  var top = 0;        // which sheet is the page being read
  var arranged = 0;   // the turn the sheets are set up for: 1 forward, -1 back, 0 at rest
  var finishTurn = null;
  var turnTimer = 0;

  function flowOf(sheet) { return sheet.firstChild; }

  function wrap() {
    var sheet = document.createElement('div');
    sheet.className = 'b-page';
    var flow = document.createElement('div');
    flow.className = 'b-flow';
    while (document.body.firstChild) flow.appendChild(document.body.firstChild);
    sheet.appendChild(flow);
    document.body.appendChild(sheet);
    sheets = [sheet];
  }

  function spare() {
    if (sheets.length > 1) return;
    var copy = sheets[0].cloneNode(true);
    document.body.appendChild(copy);
    sheets.push(copy);
    marks.draw();
  }

  function byId(id) {
    try { return sheets[top].querySelector('#' + CSS.escape(id)); } catch (ignored) { return null; }
  }

  function show(sheet, index) {
    flowOf(sheet).style.transform = 'translate3d(' + (-index * width) + 'px, 0, 0)';
  }

  // On whole device pixels: between them, text following a finger blurs and sharpens.
  function slide(sheet, x) {
    var dots = window.devicePixelRatio || 1;
    x = Math.round(x * dots) / dots;
    sheet.style.transition = 'none';
    sheet.style.transform = 'translate3d(' + x + 'px, 0, 0)';
  }

  function finishNow() {
    if (!finishTurn) return;
    var done = finishTurn;
    finishTurn = null;
    clearTimeout(turnTimer);
    done();
  }

  function animate(sheet, x, done) {
    void sheet.offsetWidth; // the sheet's starting place has to be seen before it can move from it
    sheet.style.transition = 'transform 210ms cubic-bezier(0.2, 0, 0, 1)';
    sheet.style.transform = 'translate3d(' + x + 'px, 0, 0)';
    finishTurn = done;
    turnTimer = setTimeout(finishNow, 230);
  }

  // Whether a sheet can be seen, and whether it is the one being read.
  //
  // Never `visibility: hidden` and never `inert`: WebKit does not paint a highlight in text
  // that cannot be selected, but moves it to the nearest text that can be. A highlight in
  // the copy underneath then appeared on the last words of the page being read.
  function see(sheet, visible) { sheet.style.opacity = visible ? '' : '0'; }

  function read(sheet, reading) {
    if (reading) sheet.removeAttribute('aria-hidden');
    else sheet.setAttribute('aria-hidden', 'true');
  }

  // At rest: this page on top, the next one waiting under it.
  function settle() {
    peeked = false;
    var over = sheets[top];
    var under = sheets[1 - top];
    slide(over, 0);
    over.style.zIndex = '2';
    see(over, true);
    over.classList.remove('b-moving');
    read(over, true);
    show(over, page);
    if (under) {
      slide(under, 0);
      under.style.zIndex = '1';
      see(under, page + 1 < pages);
      under.classList.remove('b-moving');
      read(under, false);
      show(under, page + 1);
    }
    arranged = 0;
  }

  function arrange(direction) {
    if (arranged === direction) return;
    if (arranged) settle();
    var over = sheets[top];
    var under = sheets[1 - top];
    if (direction > 0 || page === 0) {
      // Past either end of the chapter there is nothing of this document's to uncover.
      if (direction < 0) see(under, false);
      over.classList.add('b-moving');
    } else {
      show(under, page - 1);
      see(under, true);
      under.style.zIndex = '3';
      slide(under, -width);
      under.classList.add('b-moving');
    }
    arranged = direction;
  }

  function chapterBeyond(direction) { return !!(direction < 0 ? init.hasPrevious : init.hasNext); }

  // Finishes the turn the sheets are arranged for, or puts them back.
  function turn(direction, commit) {
    arrange(direction);
    var over = sheets[top];
    var under = sheets[1 - top];
    var next = page + direction;

    if (next < 0 || next >= pages) {
      // Into another chapter the page leaves as any other does, and the chapter opens on
      // the empty paper. At the end of the book it falls back.
      if (commit && chapterBeyond(direction)) animate(over, -direction * (width + 40), function () { host.edge(direction); });
      else animate(over, 0, settle);
      return;
    }
    if (!commit) {
      if (direction > 0) animate(over, 0, settle);
      else animate(under, -width, settle);
      return;
    }
    animate(direction > 0 ? over : under, direction > 0 ? -width - 40 : 0, function () {
      top = 1 - top;
      page = next;
      settle();
      report(true);
    });
  }

  // What the reader asked to be at, if it is in this chapter: an element, or a highlight's
  // range. Both can say where they are.
  function anchored() {
    return (markAnchor && marks.range(markAnchor)) || (anchor && byId(anchor)) || null;
  }

  function rectOf(place) { return place.getClientRects()[0] || place.getBoundingClientRect(); }

  function pageOf(place) {
    var left = rectOf(place).left - flowOf(sheets[top]).getBoundingClientRect().left;
    return Math.max(0, Math.floor((left + 1) / width));
  }

  function pageOfProgression(progression) {
    return Math.min(pages - 1, Math.max(0, Math.floor(progression * pages + 1e-6)));
  }

  function layout() {
    if (!sheets.length) return;
    finishNow();
    peeked = false;

    if (!paged()) {
      var shown = sheets[top];
      shown.style.transition = 'none';
      shown.style.transform = 'none';
      shown.style.zIndex = '';
      see(shown, true);
      shown.style.display = '';
      shown.classList.remove('b-moving');
      read(shown, true);
      flowOf(shown).style.transform = 'none';
      if (sheets[1 - top] && sheets[1 - top].style.display !== 'none') {
        sheets[1 - top].style.display = 'none';
        marks.draw();
      }
      arranged = 0;
      pages = 1;
      page = 0;
      var range = Math.max(1, root.scrollHeight - window.innerHeight);
      var spot = anchored();
      window.scrollTo(0, spot ? rectOf(spot).top + window.scrollY - settings.top : target * range);
      return;
    }

    spare();
    if (sheets[1 - top].style.display === 'none') {
      sheets[1 - top].style.display = '';
      marks.draw();
    }
    window.scrollTo(0, 0);
    // Measured, never window.innerWidth: that is a whole number, and a screen is often not
    // (1080 pixels at 2.625 is 411.43). The columns are laid out at the real width, so the
    // lost fraction adds up, page after page, until the page before shows at the edge.
    width = flowOf(sheets[top]).getBoundingClientRect().width || window.innerWidth;
    pages = Math.max(1, Math.ceil((flowOf(sheets[top]).scrollWidth - 1) / width));

    var place = anchored();
    page = place ? Math.min(pages - 1, pageOf(place)) : pageOfProgression(target);
    settle();
  }

  function progression() {
    if (paged()) return pages > 1 ? page / pages : 0;
    var range = root.scrollHeight - window.innerHeight;
    return range > 0 ? Math.min(1, Math.max(0, window.scrollY / range)) : 0;
  }

  function report(byReader) {
    if (!ready) return;
    var now = progression();
    if (byReader) {
      target = now;
      anchor = null;
      markAnchor = null;
    }
    // The app counts in pages, and will hear which one when the chapter is pages again.
    if (unrolled) return;
    host.progress(now, page, pages, !!byReader);
  }

  function relayout() {
    if (!ready) return;
    layout();
    report(false);
  }

  var pending = 0;
  function relayoutSoon() {
    if (pending) return;
    pending = requestAnimationFrame(function () {
      pending = 0;
      relayout();
    });
  }

  // With the curl (iOS), the app draws the turn: the page only says which way, and is
  // told where to be once the paper has landed (Bindery.turnTo).
  function curling() { return !!(paged() && settings.curl); }

  function go(next, animated) {
    if (curling() && animated && Math.abs(next - page) === 1) {
      host.turn(next - page);
      return;
    }
    if (!paged()) {
      window.scrollBy({ top: (next > page ? 1 : -1) * (window.innerHeight - settings.top - settings.bottom - 24), behavior: 'smooth' });
      return;
    }
    finishNow();
    if (next < 0 || next >= pages) {
      settle();
      host.edge(next < 0 ? -1 : 1);
      return;
    }
    if (animated && Math.abs(next - page) === 1) {
      turn(next - page, true);
      return;
    }
    page = next;
    settle();
    report(true);
  }

  // ------------------------------------------------------------ gestures

  function selecting() {
    var selection = window.getSelection();
    return !!selection && !selection.isCollapsed;
  }

  // A drag moves the page with the finger, by `dx` from where it rests. A touch drives this
  // here; a Mac trackpad drives it from the app (Bindery.drag), which can see when the
  // fingers lift and the wheel events here cannot.
  function dragTo(dx) {
    finishNow();
    if (!dx) { settle(); return; }
    var direction = dx < 0 ? 1 : -1;
    arrange(direction);
    dx = Math.max(-width, Math.min(width, dx));
    var next = page + direction;
    // Past either end of the book the page resists.
    if (next < 0 || next >= pages) slide(sheets[top], chapterBeyond(direction) ? dx : dx * 0.35);
    else if (direction > 0) slide(sheets[top], dx);
    else slide(sheets[1 - top], dx - width);
  }

  function dragEnd(dx, fast) {
    lastDrag = Date.now();
    finishNow();
    if (!dx) { cancelDrag(); return; }
    turn(dx < 0 ? 1 : -1, Math.abs(dx) > width * 0.18 || (fast && Math.abs(dx) > 24));
  }

  function cancelDrag() {
    finishNow();
    if (arranged) turn(arranged, false);
    else settle();
  }

  var touch = null;

  document.addEventListener('touchstart', function (event) {
    // The finger is on the page the reader sees, so that is the page it must find here:
    // words selected on a neighbour would be highlighted there.
    if (peeked) settle();
    if (event.touches.length !== 1) { touch = null; return; }
    touch = { x: event.touches[0].clientX, y: event.touches[0].clientY, at: Date.now(), dragging: false };
  }, { passive: true });

  document.addEventListener('touchmove', function (event) {
    if (!touch || !paged() || curling()) return;
    var dx = event.touches[0].clientX - touch.x;
    var dy = event.touches[0].clientY - touch.y;

    if (!touch.dragging) {
      if (Math.abs(dx) < 10 || Math.abs(dx) < Math.abs(dy) * 1.2 || selecting()) return;
      touch.dragging = true;
      // The page moves from here: from where the finger first touched, it would jump.
      touch.x = event.touches[0].clientX;
      return event.preventDefault();
    }

    event.preventDefault();
    dragTo(dx);
  }, { passive: false });

  document.addEventListener('touchend', function (event) {
    if (!touch || !touch.dragging) { touch = null; return; }
    var dx = event.changedTouches[0].clientX - touch.x;
    var fast = Math.abs(dx) / Math.max(1, Date.now() - touch.at) > 0.4;
    touch = null;
    dragEnd(dx, fast);
  }, { passive: true });

  document.addEventListener('touchcancel', function () {
    if (touch && touch.dragging) cancelDrag();
    touch = null;
  }, { passive: true });

  document.addEventListener('click', function (event) {
    if (Date.now() - lastDrag < 350) { event.preventDefault(); return; }
    var chapter = event.target.closest ? event.target.closest('.b-chapter-nav button') : null;
    if (chapter) { host.edge(Number(chapter.dataset.direction)); return; }
    if (event.target.closest && event.target.closest('.b-chapter-nav')) return;

    var link = event.target.closest ? event.target.closest('a') : null;
    var href = link && (link.getAttribute('href') || link.getAttributeNS('http://www.w3.org/1999/xlink', 'href'));
    if (href) {
      event.preventDefault();
      try { host.link(new URL(href, location.href).href); } catch (ignored) { }
      return;
    }

    if (selecting() || unrolled) return; // a tap that lets go of the selection is only that

    var mark = marks.at(event.clientX, event.clientY);
    if (mark) { host.mark(mark); return; }

    var x = event.clientX / window.innerWidth;
    if (paged() && x < 0.28) go(page - 1, true);
    else if (paged() && x > 0.72) go(page + 1, true);
    else host.tap();
  }, true);

  var scrolling = 0;
  window.addEventListener('scroll', function () {
    if (paged() || scrolling) return;
    scrolling = requestAnimationFrame(function () {
      scrolling = 0;
      report(true);
    });
  }, { passive: true });

  // A trackpad swipe or a wheel turns one page, however long its momentum runs on.
  var wheelSum = 0;
  var wheelQuietUntil = 0;
  window.addEventListener('wheel', function (event) {
    if (!paged()) return;
    event.preventDefault();
    var now = Date.now();
    if (now < wheelQuietUntil) {
      wheelQuietUntil = Math.max(wheelQuietUntil, now + 140);
      return;
    }
    wheelSum += Math.abs(event.deltaX) > Math.abs(event.deltaY) ? event.deltaX : event.deltaY;
    if (Math.abs(wheelSum) < 36) return;
    go(page + (wheelSum > 0 ? 1 : -1), true);
    wheelSum = 0;
    wheelQuietUntil = now + 380;
  }, { passive: false });

  document.addEventListener('keydown', function (event) {
    if (event.metaKey || event.ctrlKey || event.altKey) return;
    var forward = event.key === 'ArrowRight' || event.key === 'PageDown' || (event.key === ' ' && !event.shiftKey);
    var back = event.key === 'ArrowLeft' || event.key === 'PageUp' || (event.key === ' ' && event.shiftKey);
    if (paged() && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      forward = event.key === 'ArrowDown';
      back = !forward;
    }
    if (!forward && !back) return;
    if (!paged() && event.key !== 'ArrowRight' && event.key !== 'ArrowLeft') return; // scrolling keys scroll
    event.preventDefault();
    if (paged()) go(page + (forward ? 1 : -1), true);
    else if (!unrolled) host.edge(forward ? 1 : -1);
  });

  // ------------------------------------------------------------ selecting
  //
  // A selection cannot be carried from one page to the next, so while something is selected
  // a paged chapter is one long scroll: the same lines at the same width, with the selected
  // one where it was on the screen. Let go of it, and the chapter is pages again, at the
  // page with the passage on it, or with what the reader had scrolled to.

  var selected = null;   // the last selection, kept for a moment after it is let go of
  var ownSelection = ''; // what a search selected, which is not the reader selecting
  var rolling = 0;

  function describe(range) {
    var runs = range.toString();
    return range.startOffset + ':' + range.endOffset + ':' + runs;
  }

  function unroll() {
    var y = rectOf(selected).top;
    unrolled = true;
    applyMode();
    layout();
    window.scrollTo(0, Math.max(0, rectOf(selected).top + window.scrollY - y));
    target = progression();
    host.unrolled(true);
  }

  // What to have on the page: the passage, if it is in sight, or the first line that is.
  function inSight() {
    if (selected && flowOf(sheets[top]).contains(selected.startContainer)) {
      var y = rectOf(selected).top;
      if (y >= 0 && y < window.innerHeight) return selected;
    }
    var x = settings.margin + 4;
    for (var down = settings.top + 4; down < window.innerHeight; down += 12) {
      var caret = document.caretRangeFromPoint(x, down);
      if (caret && caret.startContainer.nodeType === 3 && flowOf(sheets[top]).contains(caret.startContainer)) return caret;
    }
    return null;
  }

  function roll() {
    clearTimeout(rolling);
    rolling = 0;
    if (!unrolled) return;
    var place = inSight();
    unrolled = false;
    selected = null;
    applyMode();
    layout();
    if (place) {
      page = Math.min(pages - 1, pageOf(place));
      settle();
    }
    document.body.animate([{ opacity: 0.2 }, { opacity: 1 }], { duration: 160, easing: 'ease-out' });
    report(true);
    host.unrolled(false);
  }

  document.addEventListener('selectionchange', function () {
    if (!ready || !settings.paged) return;
    if (selecting()) {
      clearTimeout(rolling);
      rolling = 0;
      var range = window.getSelection().getRangeAt(0);
      if (!flowOf(sheets[top]).contains(range.startContainer)) return;
      if (ownSelection && ownSelection === describe(range)) return;
      ownSelection = '';
      selected = range.cloneRange();
      if (!unrolled) unroll();
    } else if (unrolled && !rolling) {
      // Not at once: a selection being changed can be empty for a moment.
      rolling = setTimeout(roll, 300);
    }
  });

  window.addEventListener('resize', relayoutSoon);
  document.addEventListener('load', relayoutSoon, true); // images arriving change the page count

  // ------------------------------------------------------------ start

  // The buttons are found by the click handler above, so the copy of them in the second
  // sheet works as well as the first.
  function chapterNav() {
    if (!init.hasPrevious && !init.hasNext) return;
    var nav = document.createElement('div');
    nav.className = 'b-chapter-nav';

    function button(label, direction) {
      var element = document.createElement('button');
      element.textContent = label;
      element.dataset.direction = String(direction);
      nav.appendChild(element);
    }

    if (init.hasPrevious) button('Previous chapter', -1);
    if (init.hasNext) button('Next chapter', 1);
    document.body.appendChild(nav);
  }

  function start() {
    chapterNav();
    wrap();
    marks.set(init.marks);
    layout();
    ready = true;
    root.classList.add('b-ready');
    report(false);
    host.ready();
    if (document.fonts && document.fonts.ready) document.fonts.ready.then(relayoutSoon);
  }

  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', function () { requestAnimationFrame(start); });
  else requestAnimationFrame(start);

  window.addEventListener('load', relayoutSoon);

  // ------------------------------------------------------------ search

  // The `occurrence`th match of `query` in the chapter's text, counted the way the app's
  // search counts (BinderyKit ChapterText): case ignored, white space runs as one space.
  // Selected, so it shows, and the page it is on becomes the reader's.
  function find(query, occurrence, fallback) {
    roll();
    var sheet = sheets[top];
    var walker = document.createTreeWalker(flowOf(sheet), NodeFilter.SHOW_TEXT, {
      acceptNode: function (node) {
        return node.parentElement && node.parentElement.closest('.b-chapter-nav, script, style')
          ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT;
      }
    });
    var text = '';
    var map = [];     // for each character of `text`, its node and offset
    var space = true;
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      var value = node.nodeValue;
      for (var i = 0; i < value.length; i++) {
        var c = value[i];
        if (/\s/.test(c)) {
          if (space) continue;
          c = ' ';
          space = true;
        } else {
          space = false;
        }
        text += c.toLowerCase();
        map.push([node, i]);
      }
      // Blocks end words even when the markup has no space between them.
      var block = node.parentElement && /^(P|DIV|LI|H[1-6]|BLOCKQUOTE|TR)$/.test(node.parentElement.tagName);
      if (block && !space && node === node.parentElement.lastChild) { text += ' '; map.push([node, value.length]); space = true; }
    }

    var needle = query.trim().replace(/\s+/g, ' ').toLowerCase();
    var at = -1;
    for (var n = 0; n <= occurrence; n++) {
      at = text.indexOf(needle, at + 1);
      if (at < 0) break;
    }
    if (at < 0 || !needle) { target = fallback; anchor = null; markAnchor = null; layout(); report(true); return; }

    var range = document.createRange();
    var start = map[at];
    var end = map[at + needle.length - 1];
    range.setStart(start[0], start[1]);
    range.setEnd(end[0], Math.min(end[0].nodeValue.length, end[1] + 1));

    if (paged()) {
      var rect = range.getBoundingClientRect();
      var flow = flowOf(sheet).getBoundingClientRect();
      page = Math.max(0, Math.min(pages - 1, Math.floor((rect.left - flow.left + 1) / width)));
      settle();
    } else {
      var top0 = range.getBoundingClientRect().top + window.scrollY;
      window.scrollTo(0, Math.max(0, top0 - window.innerHeight / 3));
    }
    var selection = window.getSelection();
    ownSelection = describe(range);
    selection.removeAllRanges();
    selection.addRange(range);
    report(true);
  }

  // Answers a command of the app's once what it changed has been drawn.
  function painted(token, ok) {
    requestAnimationFrame(function () { requestAnimationFrame(function () { host.painted(token, ok); }); });
  }

  window.Bindery = {
    apply: function (next) {
      var same = sameLayout(settings, next);
      applySettings(next);
      if (same) return; // only which way pages turn: they are laid out as they were
      // Twice: the first frame applies the styles, the second sees their layout.
      requestAnimationFrame(function () { requestAnimationFrame(relayout); });
    },
    drag: function (dx) { if (ready && paged()) dragTo(dx); },
    release: function (dx, fast) { if (ready && paged()) dragEnd(dx, fast); },
    // Shows a page without moving the reader there, for the app to photograph, and says
    // when it has been drawn. Refused while the page itself is wanted: a finger that has
    // just gone down may be about to select, unless it is turning paper that lies over this
    // (`covered`). `unpeek` puts things back.
    peek: function (index, covered, token) {
      if (!ready) return;
      var touched = touch && Date.now() - touch.at < 1200; // the end of a touch can go unsaid
      if (!paged() || index < 0 || index >= pages || (touched && !covered)) { host.painted(token, false); return; }
      finishNow();
      show(sheets[top], index);
      peeked = true;
      painted(token, true);
    },
    // Back to the reader's own page, wherever that is by now. Answers whether the peek had
    // lasted until here; if not, what was photographed may be some other page.
    unpeek: function (token) {
      if (!ready) return;
      var lasted = peeked;
      if (peeked) settle();
      painted(token, lasted);
    },
    // The curl has landed on a page: be there, and say so once it is drawn.
    turnTo: function (index, token) {
      if (!ready) return;
      if (unrolled) { host.painted(token, true); return; }
      finishNow();
      index = Math.max(0, Math.min(pages - 1, index)); // laid out again since, in fewer pages
      var moved = index !== page;
      page = index;
      settle();
      if (moved) report(true);
      painted(token, true);
    },
    find: function (query, occurrence, fallback) { find(query, occurrence, fallback); },
    next: function () { go(page + 1, true); },
    previous: function () { go(page - 1, true); },
    goTo: function (value) {
      roll();
      target = value;
      anchor = null;
      markAnchor = null;
      // Pages already laid out are only turned to: the scrubber asks many times a second.
      if (ready && paged()) { finishNow(); page = pageOfProgression(value); settle(); }
      else layout();
      report(true);
    },
    anchor: function (id) {
      roll();
      anchor = id;
      markAnchor = null;
      layout();
      report(true);
    },
    // The highlights in this chapter: [{ id, text, before, after, progression, color, note }].
    marks: function (next) { marks.set(next); },
    // To the page a highlight starts on, or to `fallback` when it is not in the chapter.
    mark: function (id, fallback) {
      roll();
      markAnchor = id;
      anchor = null;
      target = fallback;
      layout();
      report(true);
    },
    selection: function () { return marks.selection(); },
    deselect: function () { window.getSelection().removeAllRanges(); }
  };
})();
