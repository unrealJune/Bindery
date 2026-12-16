// Bindery reader: finding and drawing highlights (docs/CLIENT-API.md §5.2).
//
// The same file in the Android and Apple apps, byte for byte; a test in each compares them.
// It is loaded before reader.js, which owns pages and gestures and calls in here for
// everything to do with highlights.
//
// A highlight is found by its words. The chapter's text is read once with all white space
// and invisible characters taken out ("squeezed"), because engines disagree about those and
// about nothing else, and every position below counts in that text. Nothing is ever added to
// the book's own markup: highlights are painted with the CSS Custom Highlight API, so the
// layout, and with it the page count, cannot change because something was highlighted.
(function (global) {
  'use strict';

  var CONTEXT = 64;
  var COLORS = ['yellow', 'green', 'blue', 'pink', 'purple'];
  var SKIP = /[\s­​‌‍﻿]/;
  var SKIPS = /[\s­​‌‍﻿]+/g;

  function squeeze(text) { return (text || '').replace(SKIPS, ''); }

  // How many characters `a` and `b` share, counted from their ends or from their starts.
  function shared(a, b, fromEnd) {
    var most = Math.min(a.length, b.length);
    for (var n = 0; n < most; n++) {
      if (fromEnd ? a[a.length - 1 - n] !== b[b.length - 1 - n] : a[n] !== b[n]) return n;
    }
    return most;
  }

  // Where `mark` is in squeezed `text`, as [start, end), or null.
  function match(text, mark) {
    var needle = squeeze(mark.text);
    if (!needle) return null;
    var before = squeeze(mark.before);
    var after = squeeze(mark.after);
    var near = (mark.progression || 0) * text.length;
    var best = null;
    for (var at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + 1)) {
      var end = at + needle.length;
      var score = shared(text.slice(Math.max(0, at - before.length), at), before, true)
        + shared(text.slice(end, end + after.length), after, false);
      var away = Math.abs(at - near);
      if (!best || score > best.score || (score === best.score && away < best.away)) {
        best = { at: at, end: end, score: score, away: away };
      }
    }
    return best && [best.at, best.end];
  }

  // ------------------------------------------------------------ the chapter's text

  var BLOCKS = 'p,div,li,h1,h2,h3,h4,h5,h6,blockquote,pre,tr,td,th,dt,dd,section,article,aside,figure,figcaption,header,footer,body';

  // Every run of text under `root`, in order, with where each starts in the squeezed text.
  function read(root) {
    var walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT | NodeFilter.SHOW_ELEMENT, {
      acceptNode: function (node) {
        if (node.nodeType === 3) return NodeFilter.FILTER_ACCEPT;
        if (node.matches('script, style, .b-chapter-nav')) return NodeFilter.FILTER_REJECT;
        return node.localName === 'br' ? NodeFilter.FILTER_ACCEPT : NodeFilter.FILTER_SKIP;
      }
    });
    var runs = [];
    var parts = [];
    var length = 0;
    var block = null;
    var broken = false;
    for (var node = walker.nextNode(); node; node = walker.nextNode()) {
      if (node.nodeType !== 3) { broken = true; continue; }
      var text = squeeze(node.nodeValue);
      if (!text) {
        // White space between two words of one paragraph can be a text node of its own.
        runs.push({ node: node, start: length, length: 0, newline: false });
        continue;
      }
      var within = node.parentElement && node.parentElement.closest(BLOCKS);
      runs.push({ node: node, start: length, length: text.length, newline: broken || (block !== null && within !== block) });
      parts.push(text);
      length += text.length;
      block = within;
      broken = false;
    }
    return { text: parts.join(''), runs: runs };
  }

  // The offset in `value` of its `count`th character that counts.
  function offsetOf(value, count) {
    for (var i = 0; i < value.length; i++) {
      if (SKIP.test(value[i])) continue;
      if (count-- === 0) return i;
    }
    return value.length;
  }

  function rangeOf(index, span) {
    var range = document.createRange();
    var started = false;
    for (var i = 0; i < index.runs.length; i++) {
      var run = index.runs[i];
      if (!run.length) continue;
      if (!started && span[0] < run.start + run.length) {
        range.setStart(run.node, offsetOf(run.node.nodeValue, span[0] - run.start));
        started = true;
      }
      if (started && span[1] <= run.start + run.length) {
        range.setEnd(run.node, offsetOf(run.node.nodeValue, span[1] - 1 - run.start) + 1);
        return range;
      }
    }
    return null;
  }

  // The squeezed span a range covers, or null when it covers no words.
  function spanOf(index, range) {
    var start = -1;
    var end = -1;
    for (var i = 0; i < index.runs.length; i++) {
      var run = index.runs[i];
      if (!run.length || !range.intersectsNode(run.node)) {
        if (start >= 0 && run.length) break;
        continue;
      }
      var value = run.node.nodeValue;
      if (start < 0) start = run.start + (run.node === range.startContainer ? squeeze(value.slice(0, range.startOffset)).length : 0);
      end = run.start + (run.node === range.endContainer ? squeeze(value.slice(0, range.endOffset)).length : run.length);
    }
    return end > start && start >= 0 ? [start, end] : null;
  }

  // A squeezed span as a person would copy it: single spaces, and a line break between blocks.
  function readable(index, from, to) {
    var out = '';
    for (var i = 0; i < index.runs.length; i++) {
      var run = index.runs[i];
      if (run.start > to || (run.start === to && run.length)) break;
      if (run.start + run.length < from || (run.length && run.start + run.length === from)) continue;
      var value = run.node.nodeValue;
      if (run.newline && run.start > from) out = out.replace(/ $/, '') + '\n';
      var a = from > run.start ? offsetOf(value, from - run.start) : 0;
      var b = to < run.start + run.length ? offsetOf(value, to - run.start) : value.length;
      var piece = value.slice(a, b).replace(/[­​﻿]/g, '').replace(/\s+/g, ' ');
      if (!out || /\s$/.test(out)) piece = piece.replace(/^ /, '');
      out += piece;
    }
    return out;
  }

  // Never half of a character that takes two.
  function tail(text) { return text.slice(-CONTEXT).replace(/^[\uDC00-\uDFFF]/, ''); }
  function head(text) { return text.slice(0, CONTEXT).replace(/[\uD800-\uDBFF]$/, ''); }

  // ------------------------------------------------------------ on the page

  // `roots` gives the copies of the chapter on the page, the one being read first.
  function attach(roots) {
    var indexes = new WeakMap();
    var marks = [];
    var found = {};   // id -> a range in each root, by the order the roots were read in
    var paint = global.CSS && CSS.highlights && typeof Highlight === 'function';

    function indexOf(root) {
      var index = indexes.get(root);
      if (!index) indexes.set(root, index = read(root));
      return index;
    }

    function draw() {
      var all = roots();
      var sets = {};
      found = {};
      marks.forEach(function (mark) {
        var span = all.length ? match(indexOf(all[0]).text, mark) : null;
        if (!span) return;
        found[mark.id] = all.map(function (root) { return { root: root, range: rangeOf(indexOf(root), span) }; });
        var color = COLORS.indexOf(mark.color) >= 0 ? mark.color : COLORS[0];
        found[mark.id].forEach(function (place) {
          if (!place.range) return;
          (sets[color] = sets[color] || []).push(place.range);
          if (mark.note) (sets.note = sets.note || []).push(place.range);
        });
      });
      if (!paint) return;
      COLORS.concat('note').forEach(function (name) {
        if (!sets[name]) { CSS.highlights.delete('b-' + name); return; }
        var highlight = new Highlight();
        sets[name].forEach(function (range) { highlight.add(range); });
        if (name === 'note') highlight.priority = 1;
        CSS.highlights.set('b-' + name, highlight);
      });
    }

    function rangeFor(id) {
      var top = roots()[0];
      var place = (found[id] || []).filter(function (each) { return each.root === top; })[0];
      return place ? place.range : null;
    }

    return {
      set: function (next) { marks = next || []; draw(); },
      draw: draw,
      range: rangeFor,

      // The highlight under a point of the window: the shortest, when several overlap.
      at: function (x, y) {
        var best = null;
        marks.forEach(function (mark) {
          var range = rangeFor(mark.id);
          if (!range || (best && best.text.length <= mark.text.length)) return;
          var rects = range.getClientRects();
          for (var i = 0; i < rects.length; i++) {
            var r = rects[i];
            if (x >= r.left - 2 && x <= r.right + 2 && y >= r.top - 3 && y <= r.bottom + 3) { best = mark; return; }
          }
        });
        return best && best.id;
      },

      // What is selected, as the start of a new highlight; null when that is nothing.
      selection: function () {
        var selection = global.getSelection();
        var root = roots()[0];
        if (!root || !selection || !selection.rangeCount || selection.isCollapsed) return null;
        var range = selection.getRangeAt(0);
        var index = indexOf(root);
        var span = range.intersectsNode(root) ? spanOf(index, range) : null;
        if (!span) return null;
        return {
          text: readable(index, span[0], span[1]).trim(),
          before: tail(readable(index, Math.max(0, span[0] - CONTEXT), span[0])),
          after: head(readable(index, span[1], Math.min(index.text.length, span[1] + CONTEXT))),
          progression: span[0] / index.text.length
        };
      }
    };
  }

  global.BinderyMarks = { attach: attach, match: match, squeeze: squeeze };
})(typeof window === 'undefined' ? globalThis : window);
