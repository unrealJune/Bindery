// Bindery reader: pagination, gestures, and the position the app stores.
//
// This is the Android reader's script (clients/android/.../assets/reader/reader.js) with
// what a Mac and an iPad keyboard need added: the wheel, the arrow keys, and text scale
// done in CSS. Keep the two in step; the host interface is the same on both.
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
  var ready = false;
  var lastDrag = 0;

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
    // iOS scales text here; on the Mac the app zooms the page instead and sends 100.
    style.setProperty('-webkit-text-size-adjust', (next.scale || 100) + '%', 'important');
    style.setProperty('text-size-adjust', (next.scale || 100) + '%', 'important');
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

  function pageOfElement(element) {
    return unshifted(function () {
      return Math.max(0, Math.floor((element.getBoundingClientRect().left + 1) / width));
    });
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
      var element = anchor && document.getElementById(anchor);
      window.scrollTo(0, element ? element.getBoundingClientRect().top + window.scrollY - settings.top : target * range);
      return;
    }

    window.scrollTo(0, 0);
    width = window.innerWidth;
    var total = unshifted(function () { return root.scrollWidth; });
    pages = Math.max(1, Math.ceil((total - 1) / width));

    var anchored = anchor && document.getElementById(anchor);
    page = anchored ? Math.min(pages - 1, pageOfElement(anchored)) : pageOfProgression(target);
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

  // A drag moves the page with the finger, by `dx` from where it rests. A touch drives this
  // here; a Mac trackpad drives it from the app (Bindery.drag), which can see when the
  // fingers lift and the wheel events here cannot.
  function dragTo(dx) {
    // Past either end of the chapter the page resists: there is something there (the next
    // chapter), but it is not this document's to show.
    var atEdge = (page === 0 && dx > 0) || (page === pages - 1 && dx < 0);
    shift(-page * width + (atEdge ? dx * 0.35 : dx), false);
  }

  function dragEnd(dx, fast) {
    lastDrag = Date.now();
    if (Math.abs(dx) > width * 0.18 || (fast && Math.abs(dx) > 24)) go(page + (dx < 0 ? 1 : -1), true);
    else place(true);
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

  // A trackpad swipe or a wheel turns one page, however long its momentum runs on.
  var wheelSum = 0;
  var wheelQuietUntil = 0;
  window.addEventListener('wheel', function (event) {
    if (!settings.paged) return;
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
    if (settings.paged && (event.key === 'ArrowDown' || event.key === 'ArrowUp')) {
      forward = event.key === 'ArrowDown';
      back = !forward;
    }
    if (!forward && !back) return;
    if (!settings.paged && event.key !== 'ArrowRight' && event.key !== 'ArrowLeft') return; // scrolling keys scroll
    event.preventDefault();
    if (settings.paged) go(page + (forward ? 1 : -1), true);
    else host.edge(forward ? 1 : -1);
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
    drag: function (dx) { if (settings.paged) dragTo(dx); },
    release: function (dx, fast) { if (settings.paged) dragEnd(dx, fast); },
    next: function () { go(page + 1, true); },
    previous: function () { go(page - 1, true); },
    goTo: function (value) {
      target = value;
      anchor = null;
      layout();
      report(true);
    },
    anchor: function (id) {
      anchor = id;
      layout();
      report(true);
    }
  };
})();
