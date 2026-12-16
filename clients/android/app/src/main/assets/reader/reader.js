// Bindery reader: pagination, gestures, and the position the app stores.
//
// One chapter (spine item) is one document. Paginated, the body is a single CSS column the
// width of the screen and the chapter's remaining columns sit off to the right; turning a
// page moves the body left by one screen. The app is told about progress as a fraction of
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
  var marks = window.BinderyMarks.attach(function () { return document.body ? [document.body] : []; });

  // While text is selected, a paged chapter is laid out as a scroll (see `unroll`).
  var unrolled = false;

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
    // Spacing in em, so it grows with the text; null leaves the book's own.
    style.setProperty('--b-letter', (next.letterSpacing || 0) + 'em');
    style.setProperty('--b-word', (next.wordSpacing || 0) + 'em');
    style.setProperty('--b-para', (next.paragraphSpacing || 0) + 'em');
    style.setProperty('--b-indent', (next.paragraphIndent || 0) + 'em');
  }

  applySettings(settings);

  // ------------------------------------------------------------ paginated layout

  function shift(x, animate) {
    var body = document.body;
    body.style.transition = animate ? 'transform 280ms cubic-bezier(0.2, 0, 0, 1)' : 'none';
    body.style.transform = 'translate3d(' + x + 'px, 0, 0)';
  }

  function place(animate) {
    shift(-page * width, animate);
  }

  function unshifted(measure) {
    var body = document.body;
    var transform = body.style.transform;
    body.style.transition = 'none';
    body.style.transform = 'none';
    var value = measure();
    body.style.transform = transform;
    return value;
  }

  // What the reader asked to be at, if it is in this chapter: an element, or a highlight's
  // range. Both can say where they are.
  function anchored() {
    return (markAnchor && marks.range(markAnchor)) || (anchor && document.getElementById(anchor)) || null;
  }

  function rectOf(place) { return place.getClientRects()[0] || place.getBoundingClientRect(); }

  function pageOf(place) {
    return unshifted(function () { return Math.max(0, Math.floor((rectOf(place).left + 1) / width)); });
  }

  function pageOfProgression(progression) {
    return Math.min(pages - 1, Math.max(0, Math.floor(progression * pages + 1e-6)));
  }

  function layout() {
    if (!document.body) return;

    if (!paged()) {
      document.body.style.transition = 'none';
      document.body.style.transform = 'none';
      pages = 1;
      page = 0;
      var range = Math.max(1, root.scrollHeight - window.innerHeight);
      var spot = anchored();
      window.scrollTo(0, spot ? rectOf(spot).top + window.scrollY - settings.top : target * range);
      return;
    }

    window.scrollTo(0, 0);
    // Measured, never window.innerWidth: that is a whole number, and a screen is often not
    // (1080 pixels at 2.625 is 411.43). The columns are laid out at the real width, so the
    // lost fraction adds up, page after page, until the page before shows at the edge.
    width = document.body.getBoundingClientRect().width || window.innerWidth;
    var total = unshifted(function () { return root.scrollWidth; });
    pages = Math.max(1, Math.ceil((total - 1) / width));

    var spot = anchored();
    page = spot ? Math.min(pages - 1, pageOf(spot)) : pageOfProgression(target);
    place(false);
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

  function go(next, animate) {
    if (!paged()) {
      window.scrollBy({ top: (next > page ? 1 : -1) * (window.innerHeight - settings.top - settings.bottom - 24), behavior: 'smooth' });
      return;
    }
    if (next < 0 || next >= pages) {
      place(animate);
      host.edge(next < 0 ? -1 : 1);
      return;
    }
    page = next;
    place(animate);
    report(true);
  }

  // ------------------------------------------------------------ gestures

  function selecting() {
    var selection = window.getSelection();
    return !!selection && !selection.isCollapsed;
  }

  var touch = null;

  document.addEventListener('touchstart', function (event) {
    if (event.touches.length !== 1) { touch = null; return; }
    touch = { x: event.touches[0].clientX, y: event.touches[0].clientY, at: Date.now(), dragging: false };
  }, { passive: true });

  document.addEventListener('touchmove', function (event) {
    if (!touch || !paged()) return;
    var dx = event.touches[0].clientX - touch.x;
    var dy = event.touches[0].clientY - touch.y;

    if (!touch.dragging) {
      if (Math.abs(dx) < 10 || Math.abs(dx) < Math.abs(dy) * 1.2 || selecting()) return;
      touch.dragging = true;
    }

    event.preventDefault();
    // Past either end of the chapter the page resists: there is something there (the next
    // chapter), but it is not this document's to show.
    var atEdge = (page === 0 && dx > 0) || (page === pages - 1 && dx < 0);
    shift(-page * width + (atEdge ? dx * 0.35 : dx), false);
  }, { passive: false });

  document.addEventListener('touchend', function (event) {
    if (!touch || !touch.dragging) { touch = null; return; }
    var dx = event.changedTouches[0].clientX - touch.x;
    var fast = Math.abs(dx) / Math.max(1, Date.now() - touch.at) > 0.4;
    touch = null;
    lastDrag = Date.now();

    if (Math.abs(dx) > width * 0.18 || (fast && Math.abs(dx) > 24)) go(page + (dx < 0 ? 1 : -1), true);
    else place(true);
  }, { passive: true });

  document.addEventListener('touchcancel', function () {
    if (touch && touch.dragging) place(true);
    touch = null;
  }, { passive: true });

  document.addEventListener('click', function (event) {
    if (Date.now() - lastDrag < 350) { event.preventDefault(); return; }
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
    return range.startOffset + ':' + range.endOffset + ':' + range.toString();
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
    if (selected && document.body.contains(selected.startContainer)) {
      var y = rectOf(selected).top;
      if (y >= 0 && y < window.innerHeight) return selected;
    }
    var x = settings.margin + 4;
    for (var down = settings.top + 4; down < window.innerHeight; down += 12) {
      var caret = document.caretRangeFromPoint(x, down);
      if (caret && caret.startContainer.nodeType === 3 && document.body.contains(caret.startContainer)) return caret;
    }
    return null;
  }

  function roll() {
    clearTimeout(rolling);
    rolling = 0;
    if (!unrolled) return;
    var spot = inSight();
    unrolled = false;
    selected = null;
    applyMode();
    layout();
    if (spot) {
      page = Math.min(pages - 1, pageOf(spot));
      place(false);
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
      if (!document.body.contains(range.startContainer)) return;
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

  function chapterNav() {
    if (!init.hasPrevious && !init.hasNext) return;
    var nav = document.createElement('div');
    nav.className = 'b-chapter-nav';

    function button(label, direction) {
      var element = document.createElement('button');
      element.textContent = label;
      element.addEventListener('click', function () { host.edge(direction); });
      nav.appendChild(element);
    }

    if (init.hasPrevious) button('Previous chapter', -1);
    if (init.hasNext) button('Next chapter', 1);
    document.body.appendChild(nav);
    nav.style.display = settings.paged ? 'none' : 'flex';
  }

  function start() {
    chapterNav();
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
  // search counts (BookSearch.kt): case ignored, white space runs as one space. Selected,
  // so it shows, and the page it is on becomes the reader's. Not found: `fallback`, the
  // match's place as a fraction of the chapter.
  function find(query, occurrence, fallback) {
    roll();
    var walker = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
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
      var left = unshifted(function () { return range.getBoundingClientRect().left; });
      page = Math.max(0, Math.min(pages - 1, Math.floor((left + 1) / width)));
      place(false);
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

  window.Bindery = {
    find: function (query, occurrence, fallback) { if (ready) find(query, occurrence, fallback); },
    apply: function (next) {
      applySettings(next);
      var nav = document.querySelector('.b-chapter-nav');
      if (nav) nav.style.display = next.paged ? 'none' : 'flex';
      // Twice: the first frame applies the styles, the second sees their layout.
      requestAnimationFrame(function () { requestAnimationFrame(relayout); });
    },
    next: function () { go(page + 1, true); },
    previous: function () { go(page - 1, true); },
    goTo: function (value) {
      roll();
      target = value;
      anchor = null;
      markAnchor = null;
      // Pages already laid out are only turned to: the scrubber asks many times a second.
      if (ready && paged()) { page = pageOfProgression(value); place(false); }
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
