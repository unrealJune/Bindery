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

  function applySettings(next) {
    settings = next;
    root.classList.toggle('b-paged', !!next.paged);
    root.classList.toggle('b-scroll', !next.paged);
    root.classList.toggle('b-font', !!next.font);
    root.classList.toggle('b-lh', next.lineHeight > 0);
    root.classList.toggle('b-justify', !!next.justify);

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

    if (!settings.paged) {
      document.body.style.transform = 'none';
      pages = 1;
      page = 0;
      var range = Math.max(1, root.scrollHeight - window.innerHeight);
      var spot = anchored();
      window.scrollTo(0, spot ? rectOf(spot).top + window.scrollY - settings.top : target * range);
      return;
    }

    window.scrollTo(0, 0);
    width = window.innerWidth;
    var total = unshifted(function () { return root.scrollWidth; });
    pages = Math.max(1, Math.ceil((total - 1) / width));

    var spot = anchored();
    page = spot ? Math.min(pages - 1, pageOf(spot)) : pageOfProgression(target);
    place(false);
  }

  function progression() {
    if (settings.paged) return pages > 1 ? page / pages : 0;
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
    if (!settings.paged) {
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
    if (!touch || !settings.paged) return;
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

    if (selecting()) return;

    var mark = marks.at(event.clientX, event.clientY);
    if (mark) { host.mark(mark); return; }

    var x = event.clientX / window.innerWidth;
    if (settings.paged && x < 0.28) go(page - 1, true);
    else if (settings.paged && x > 0.72) go(page + 1, true);
    else host.tap();
  }, true);

  var scrolling = 0;
  window.addEventListener('scroll', function () {
    if (settings.paged || scrolling) return;
    scrolling = requestAnimationFrame(function () {
      scrolling = 0;
      report(true);
    });
  }, { passive: true });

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

  window.Bindery = {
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
      target = value;
      anchor = null;
      markAnchor = null;
      layout();
      report(true);
    },
    anchor: function (id) {
      anchor = id;
      markAnchor = null;
      layout();
      report(true);
    },
    // The highlights in this chapter: [{ id, text, before, after, progression, color, note }].
    marks: function (next) { marks.set(next); },
    // To the page a highlight starts on, or to `fallback` when it is not in the chapter.
    mark: function (id, fallback) {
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
