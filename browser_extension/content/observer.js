// Gerald Browser Bridge - realtime page observer (content script, ISOLATED world).
//
// Injected on demand by the service worker (chrome.scripting.executeScript) into
// AGENT-TOUCHED TABS ONLY - never declared in manifest content_scripts, so it is
// never present in the user's own tabs. It keeps a live, bounded snapshot of the
// interactive elements of the page (refs e<k>@<epoch>), refreshed by a
// MutationObserver plus scroll/resize events, and hands it to the service worker
// when asked (pull model: the daemon only receives a snapshot when it asks).
//
// Privacy contract (mirrors veilbrowse): this file NEVER reads el.value or the
// value/text of a form field, never reads cookie/localStorage, and never reads
// textContent of an <input>/<textarea>/<select>. Password fields are reported as
// { role: 'textbox', sensitive: true } with a label/placeholder-only name.
//
// Classic script, IIFE, no imports, no top-level await, no eval.

(function () {
  'use strict';

  // Classic SW injects this file more than once on a tab if a previous
  // injection raced; the guard makes re-injection a no-op so the ref registry
  // and the MutationObserver are never duplicated.
  if (globalThis.__GERALD_OBSERVER_V1__) return;
  globalThis.__GERALD_OBSERVER_V1__ = true;

  var VERSION = 1;
  var MAX_CANDIDATES = 2000;   // enumerate at most this many matches
  var MAX_EMIT_HARD = 300;     // never emit more than this many elements
  var MAX_NAME_CHARS = 80;
  var MAX_REF_BEFORE_BUMP = 5000; // infinite scroll safety valve
  var DEBOUNCE_MS = 250;
  var STORM_RECORDS = 2000;    // a single batch bigger than this = storm mode

  // Candidate selector, shared with the dirty filter below. Keep in sync with
  // the role/keep set in observer_host.js.
  var INTERACTIVE = [
    'a[href]', 'button', 'input', 'select', 'textarea', 'summary', 'label',
    '[role="button"]', '[role="link"]', '[role="checkbox"]', '[role="radio"]',
    '[role="tab"]', '[role="menuitem"]', '[role="option"]', '[role="switch"]',
    '[role="combobox"]', '[role="textbox"]', '[contenteditable=""]',
    '[contenteditable="true"]', '[tabindex]:not([tabindex="-1"])',
    'audio[controls]', 'video[controls]',
  ].join(',');

  var ATTR_FILTER = [
    'disabled', 'hidden', 'aria-hidden', 'aria-expanded', 'role', 'class',
    'style', 'href', 'value', 'checked', 'tabindex', 'aria-label', 'type',
  ];

  // Ref registry. WeakMap: element -> ref string ("e17@3"). Map: ref -> element
  // (pruned when the node leaves the document). retired: ref -> epoch, so a
  // later click reports 'removed' instead of 'unknown_ref'.
  var refOf = new WeakMap();
  var elOf = new Map();
  var retired = new Map();

  var epoch = 0;        // assigned by the service worker; 0 = not yet adopted
  var nextRef = 1;      // never reused inside one epoch
  var seq = 0;          // increments on every scan that produced a snapshot
  var lastSnapshot = null;
  var lastSentAt = 0;
  var epochResetRequested = false;

  var dirty = false;
  var debounceTimer = null;
  var stormUntil = 0;
  var scanCount = 0;

  // -------------------------------------------------------------------------
  // Small helpers
  // -------------------------------------------------------------------------

  function clampText(value, max) {
    var s = String(value == null ? '' : value).replace(/\s+/g, ' ').trim();
    if (s.length <= max) return s;
    return s.slice(0, max) + '\u2026';
  }

  function refFor(el) {
    if (epoch <= 0) return null;
    var existing = refOf.get(el);
    if (existing) return existing;
    if (nextRef > MAX_REF_BEFORE_BUMP) {
      // Infinite scroll grew the ref space past the budget: ask the SW for an
      // epoch bump instead of handing out endlessly growing ids.
      if (!epochResetRequested) {
        epochResetRequested = true;
        try {
          chrome.runtime.sendMessage({ type: 'gerald:observer/epoch-bump', from: epoch });
        } catch (_e) { /* the SW may be asleep; the next flush still works */ }
      }
      return null;
    }
    var ref = 'e' + nextRef + '@' + epoch;
    nextRef += 1;
    refOf.set(el, ref);
    elOf.set(ref, el);
    return ref;
  }

  function parseRef(ref) {
    var m = /^e(\d+)@(\d+)$/.exec(String(ref || ''));
    if (!m) return null;
    return { n: Number(m[1]), epoch: Number(m[2]) };
  }

  function isVisible(el) {
    if (!el || !el.isConnected) return false;
    var r = el.getBoundingClientRect();
    if (!(r.width > 1 && r.height > 1)) return false;
    var check = el.checkVisibility;
    if (typeof check === 'function') {
      try {
        if (!el.checkVisibility({ checkVisibilityCSS: true })) return false;
      } catch (_e) { /* older signature */ }
    }
    return true;
  }

  function roleOf(el, tag) {
    var explicit = el.getAttribute('role');
    if (explicit) return clampText(explicit, 32).toLowerCase();
    if (tag === 'input') {
      var type = String(el.getAttribute('type') || 'text').toLowerCase();
      if (type === 'checkbox') return 'checkbox';
      if (type === 'radio') return 'radio';
      if (type === 'button' || type === 'submit' || type === 'reset') return 'button';
      if (type === 'range') return 'slider';
      if (type === 'file') return 'file';
      if (type === 'search') return 'searchbox';
      return 'textbox';
    }
    if (tag === 'a') return 'link';
    if (tag === 'button' || tag === 'summary') return 'button';
    if (tag === 'textarea') return 'textbox';
    if (tag === 'select') return 'combobox';
    if (el.getAttribute('contenteditable') === '' || el.getAttribute('contenteditable') === 'true') {
      return 'textbox';
    }
    return tag;
  }

  // Accessible-name derivation. NEVER touches el.value, and never reads text of
  // a form control (its innerText can echo a typed value on some widgets).
  function nameOf(el, tag) {
    var label = el.getAttribute('aria-label');
    if (label && label.trim()) return clampText(label, MAX_NAME_CHARS);
    var labelledby = el.getAttribute('aria-labelledby');
    if (labelledby) {
      var parts = [];
      var ids = labelledby.split(/\s+/).slice(0, 4);
      for (var i = 0; i < ids.length; i += 1) {
        var target = document.getElementById(ids[i]);
        if (target) parts.push(String(target.textContent || ''));
      }
      var joined = clampText(parts.join(' '), MAX_NAME_CHARS);
      if (joined) return joined;
    }
    var alt = el.getAttribute('alt');
    if (alt && alt.trim()) return clampText(alt, MAX_NAME_CHARS);
    var placeholder = el.getAttribute('placeholder');
    if (placeholder && placeholder.trim()) return clampText(placeholder, MAX_NAME_CHARS);
    var title = el.getAttribute('title');
    if (title && title.trim()) return clampText(title, MAX_NAME_CHARS);
    var FORMS = { input: 1, textarea: 1, select: 1, option: 1 };
    if (FORMS[tag]) {
      // Only a <label> association may supply a name for a form control.
      var id = el.getAttribute('id');
      if (id) {
        var lab = null;
        try {
          lab = document.querySelector('label[for="' + (window.CSS && CSS.escape ? CSS.escape(id) : id.replace(/"/g, '')) + '"]');
        } catch (_e) { lab = null; }
        if (lab) {
          var text = clampText(lab.textContent, MAX_NAME_CHARS);
          if (text) return text;
        }
      }
      return '';
    }
    var inner = clampText(el.innerText || el.textContent || '', MAX_NAME_CHARS);
    return inner;
  }

  function rectOf(el) {
    var r = el.getBoundingClientRect();
    return {
      x: Math.round(r.x),
      y: Math.round(r.y),
      w: Math.round(r.width),
      h: Math.round(r.height),
    };
  }

  // True only when something OTHER than the element (or its own subtree) is on
  // top of its center point. An obscured control is still clickable by a real
  // user, so this is reported, never used to filter the element out.
  function obscuredAt(el, rect) {
    try {
      var cx = rect.x + Math.floor(rect.w / 2);
      var cy = rect.y + Math.floor(rect.h / 2);
      if (cx < 0 || cy < 0 || cx > window.innerWidth || cy > window.innerHeight) return false;
      var top = document.elementFromPoint(cx, cy);
      if (!top) return false;
      if (top === el || el.contains(top) || top.contains(el)) return false;
      return top !== document.documentElement && top !== document.body;
    } catch (_e) {
      return false;
    }
  }

  // -------------------------------------------------------------------------
  // Scan
  // -------------------------------------------------------------------------

  function orderedCandidates() {
    var all;
    try {
      all = document.querySelectorAll(INTERACTIVE);
    } catch (_e) {
      return [];
    }
    var list = [];
    var limit = Math.min(all.length, MAX_CANDIDATES);
    for (var i = 0; i < limit; i += 1) list.push(all[i]);
    return list;
  }

  function collect(maxElements) {
    var cap = Math.max(1, Math.min(MAX_EMIT_HARD, Number(maxElements) || 120));
    var nodes = orderedCandidates();
    var out = [];
    var emitted = new Set();
    var truncated = nodes.length > cap;

    // Interactive + in-viewport first, then document order (Set-of-marks
    // ordering: what the model can see right now comes first).
    var inView = [];
    var offView = [];
    for (var i = 0; i < nodes.length; i += 1) {
      var el = nodes[i];
      if (!isVisible(el)) continue;
      var r = el.getBoundingClientRect();
      var onScreen = r.bottom > 0 && r.right > 0 &&
        r.top < window.innerHeight && r.left < window.innerWidth;
      (onScreen ? inView : offView).push(el);
    }
    var ordered = inView.concat(offView);

    for (var j = 0; j < ordered.length; j += 1) {
      if (out.length >= cap) { truncated = true; break; }
      var node = ordered[j];
      // Ancestor collapse: a candidate inside one we already emitted is noise.
      var dup = false;
      if (emitted.size > 0) {
        var parent = node.parentElement;
        while (parent && parent !== document.body) {
          if (emitted.has(parent)) { dup = true; break; }
          parent = parent.parentElement;
        }
      }
      if (dup) continue;

      var ref = refFor(node);
      if (!ref) break; // ref space exhausted; epoch bump requested
      var tag = String(node.tagName || '').toLowerCase();
      var rect = rectOf(node);
      var type = tag === 'input' ? String(node.getAttribute('type') || 'text').toLowerCase() : '';
      var sensitive = tag === 'input' && type === 'password';
      var record = {
        ref: ref,
        tag: tag,
        role: roleOf(node, tag),
        name: nameOf(node, tag),
        rect: [rect.x, rect.y, rect.w, rect.h],
        obscured: obscuredAt(node, rect),
      };
      if (tag === 'a') {
        var href = String(node.getAttribute('href') || '');
        if (href) record.href = clampText(href, 200);
      }
      if (tag === 'input') record.inputType = type || 'text';
      if (sensitive) record.sensitive = true;
      if (node.disabled === true || node.getAttribute('aria-disabled') === 'true') {
        record.disabled = true;
      }
      out.push(record);
      emitted.add(node);
    }

    // Prune refs whose element left the document; keep them as retired so a
    // later click says 'removed' instead of 'unknown_ref'.
    elOf.forEach(function (el, ref) {
      if (!el.isConnected) {
        elOf.delete(ref);
        if (retired.size < 2000) retired.set(ref, epoch);
      }
    });

    return { elements: out, truncated: truncated, candidates: nodes.length };
  }

  function snapshot(maxElements) {
    if (epoch <= 0) return null;
    var result = collect(maxElements);
    seq += 1;
    scanCount += 1;
    var snap = {
      epoch: epoch,
      seq: seq,
      ts: Date.now(),
      url: String(location.href || ''),
      title: clampText(document.title || '', 200),
      viewport: {
        w: Math.round(window.innerWidth || 0),
        h: Math.round(window.innerHeight || 0),
        dpr: Number(window.devicePixelRatio) || 1,
      },
      scroll: {
        x: Math.round(window.scrollX || 0),
        y: Math.round(window.scrollY || 0),
        maxY: Math.max(0, Math.round(
          (document.documentElement ? document.documentElement.scrollHeight : 0) - window.innerHeight,
        )),
      },
      elementCount: result.elements.length,
      truncated: result.truncated,
      candidates: result.candidates,
      framesSkipped: 0,
      epochReset: false,
      elements: result.elements,
    };
    lastSnapshot = snap;
    return snap;
  }

  function post() {
    if (epoch <= 0) return null;
    var snap = snapshot(120);
    if (!snap) return null;
    lastSentAt = Date.now();
    try {
      chrome.runtime.sendMessage({ type: 'gerald-obs-snap', snapshot: snap, dirty: true });
    } catch (_e) { /* SW asleep; the next flush still answers */ }
    return snap;
  }

  // -------------------------------------------------------------------------
  // Mutation observation + throttling
  // -------------------------------------------------------------------------

  function batchIsCheap(records) {
    // Ignore attribute churn on nodes that are neither interactive nor inside a
    // tracked element, and pure text-node add/remove.
    for (var i = 0; i < records.length; i += 1) {
      var rec = records[i];
      if (rec.type === 'attributes') {
        var t = rec.target;
        if (!t || t.nodeType !== 1) continue;
        var isInteractive = false;
        try { isInteractive = t.matches(INTERACTIVE); } catch (_e) { isInteractive = false; }
        if (isInteractive) return false;
        if (t.closest && t.closest('a[href],button,input,select,textarea,label,summary')) return false;
        continue;
      }
      if (rec.type === 'childList') {
        var lists = [rec.addedNodes, rec.removedNodes];
        for (var k = 0; k < lists.length; k += 1) {
          var nl = lists[k];
          if (!nl) continue;
          for (var m = 0; m < nl.length; m += 1) {
            if (nl[m].nodeType === 1) return false; // an element changed
          }
        }
      }
    }
    return true;
  }

  function scheduleScan(delay) {
    if (debounceTimer !== null) return;
    var wait = typeof delay === 'number' ? delay : DEBOUNCE_MS;
    var storm = Date.now() < stormUntil;
    if (storm) wait = Math.max(wait, 1000);
    debounceTimer = setTimeout(function () {
      debounceTimer = null;
      if (!dirty) return;
      dirty = false;
      if (Date.now() < stormUntil) {
        // Still storming: one scan per second at most.
        scheduleScan(1000);
        return;
      }
      post();
    }, wait);
  }

  var observer = new MutationObserver(function (records) {
    if (!records || records.length === 0) return;
    if (records.length > STORM_RECORDS) {
      stormUntil = Date.now() + 2000; // coalesce: at most one scan per second
    }
    if (batchIsCheap(records)) return;
    dirty = true;
    scheduleScan();
  });

  try {
    observer.observe(document.documentElement || document, {
      childList: true,
      subtree: true,
      attributes: true,
      attributeFilter: ATTR_FILTER,
      characterData: false,
    });
  } catch (_e) { /* document not ready; the SW flush still works */ }

  // Scroll / resize only move elements: refresh rects without re-allocating refs.
  var viewTimer = null;
  function onViewportChanged() {
    if (viewTimer !== null) return;
    viewTimer = setTimeout(function () {
      viewTimer = null;
      dirty = true;
      scheduleScan(50);
    }, 120);
  }
  window.addEventListener('scroll', onViewportChanged, { passive: true, capture: true });
  window.addEventListener('resize', onViewportChanged, { passive: true });

  // -------------------------------------------------------------------------
  // Ref resolution (used by browser_click/type_text with params.ref)
  // -------------------------------------------------------------------------

  var CLICKABLE_ANCESTOR =
    'a[href],button,input,select,textarea,label,summary,[role="button"],[role="link"],' +
    '[role="checkbox"],[role="radio"],[role="tab"],[role="menuitem"],[role="switch"],' +
    '[onclick],[tabindex]';

  function describeNode(el) {
    if (!el) return null;
    var tag = String(el.tagName || '').toLowerCase();
    var id = el.getAttribute && el.id ? '#' + String(el.id).slice(0, 40) : '';
    return tag + id;
  }

  function resolveRef(ref, action) {
    var parsed = parseRef(ref);
    if (!parsed) return { ok: false, reason: 'bad_ref' };
    if (epoch <= 0 || parsed.epoch !== epoch) {
      return { ok: false, reason: 'epoch_changed', currentEpoch: epoch };
    }
    if (retired.has(ref)) return { ok: false, reason: 'removed' };
    var el = elOf.get(ref);
    if (!el) return { ok: false, reason: 'unknown_ref' };
    if (!el.isConnected) {
      elOf.delete(ref);
      retired.set(ref, epoch);
      return { ok: false, reason: 'removed' };
    }
    if (el.disabled === true || el.getAttribute('aria-disabled') === 'true') {
      return { ok: false, reason: 'disabled', ref: ref, epoch: epoch };
    }
    if (!isVisible(el)) return { ok: false, reason: 'not_visible', ref: ref, epoch: epoch };

    var r = el.getBoundingClientRect();
    var fullyVisible = r.top >= 0 && r.left >= 0 &&
      r.bottom <= window.innerHeight && r.right <= window.innerWidth;
    var scrolled = false;
    if (!fullyVisible && typeof el.scrollIntoView === 'function') {
      try {
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        scrolled = true;
      } catch (_e) {
        try { el.scrollIntoView(); scrolled = true; } catch (_e2) { /* ignore */ }
      }
    }
    var after = el.getBoundingClientRect();
    var point = {
      x: Math.round(after.x + after.width / 2),
      y: Math.round(after.y + after.height / 2),
    };
    var obscuredBy = null;
    try {
      var top = document.elementFromPoint(point.x, point.y);
      if (top && top !== document.documentElement && top !== document.body && !el.contains(top) && !top.contains(el)) {
        obscuredBy = describeNode(top);
      }
    } catch (_e) { /* ignore */ }

    // A real click marks the cache dirty: menus/dialogs often open as a result.
    dirty = true;
    scheduleScan(200);

    return {
      ok: true,
      ref: ref,
      epoch: epoch,
      action: action || 'click',
      rect: {
        x: Math.round(after.x),
        y: Math.round(after.y),
        w: Math.round(after.width),
        h: Math.round(after.height),
      },
      point: point,
      dpr: Number(window.devicePixelRatio) || 1,
      obscuredBy: obscuredBy,
      scrolled: scrolled,
    };
  }

  // -------------------------------------------------------------------------
  // Messaging
  // -------------------------------------------------------------------------

  chrome.runtime.onMessage.addListener(function (message, sender, sendResponse) {
    if (!message || typeof message !== 'object') return false;
    if (message.type === 'gerald:observer/ping') {
      sendResponse({
        ok: true,
        version: VERSION,
        epoch: epoch,
        seq: seq,
        nextRef: nextRef,
        elements: lastSnapshot ? lastSnapshot.elementCount : 0,
      });
      return false;
    }
    if (message.type === 'gerald:observer/set-epoch') {
      var nextEpoch = Number(message.epoch);
      if (Number.isFinite(nextEpoch) && nextEpoch > 0 && nextEpoch !== epoch) {
        var reset = message.reset === true || nextEpoch < epoch;
        epoch = nextEpoch;
        if (reset) {
          refOf = new WeakMap();
          elOf = new Map();
          retired = new Map();
          nextRef = 1;
          seq = 0;
          lastSnapshot = null;
          epochResetRequested = false;
        }
      }
      sendResponse({ ok: true, epoch: epoch, nextRef: nextRef, seq: seq });
      return false;
    }
    if (message.type === 'gerald:observer/flush') {
      var snap = snapshot(message.max_elements);
      if (!snap) {
        sendResponse({ ok: false, reason: 'no_epoch' });
        return false;
      }
      sendResponse({ ok: true, snapshot: snap });
      return false;
    }
    if (message.type === 'gerald:observer/resolve') {
      var resolved = resolveRef(message.ref, message.action);
      sendResponse(resolved);
      return false;
    }
    return false;
  });

  // Tell the worker the script is live; it replies with the authoritative epoch.
  try {
    chrome.runtime.sendMessage({ type: 'gerald:observer/ready' });
  } catch (_e) { /* SW asleep; ping will adopt it */ }
})();
