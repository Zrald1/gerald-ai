// Gerald Browser Bridge - observer host (service-worker side).
//
// Owns everything the injected content script (content/observer.js) needs on
// the worker side: agent-tab ownership, epoch allocation + persistence, the
// per-tab snapshot store, `browser_observe` (pull model + bounded long-poll)
// and ref resolution for `browser_click` / `browser_type_text`.
//
// Loaded by background.js through importScripts() (classic service worker).
// It deliberately shares the worker's global helpers (makeError, getState,
// setState, sleep, clampInt) - those are declared by background.js and only
// called at runtime, never while this file evaluates.
//
// Design notes:
//  * The content script never invents an epoch: this file assigns it and the
//    script adopts it, so refs stay valid across service-worker restarts.
//  * Epochs are persisted in chrome.storage.session (cleared on browser
//    restart) so a restarted worker never hands out a duplicate epoch.
//  * The observer is injected ONLY into agent-touched tabs (privacy contract).

(function (global) {
  'use strict';

  var OBSERVER_FILE = 'content/observer.js';
  var MAX_ELEMENTS_DEFAULT = 120;
  var MAX_ELEMENTS_CAP = 300;
  var WAIT_MS_CAP = 3000;
  var EPOCH_KEY_PREFIX = 'obs:epoch:';
  var MAX_TRACKED_TABS = 32;

  var agentTabs = new Set();       // tabIds the agent has touched this session
  var agentTabsLoaded = false;
  var epochCache = new Map();      // tabId -> epoch (int)
  var snapshots = new Map();       // tabId -> last snapshot received/posted
  var waiters = new Map();         // tabId -> [{resolve, timer}]
  var ensuredAt = new Map();       // tabId -> last successful ensure timestamp

  function makeObsError(code, message, extra) {
    return makeError(code, message, Object.assign({ sent: false, may_have_run: false }, extra || {}));
  }

  // -------------------------------------------------------------------------
  // Agent-tab ownership
  // -------------------------------------------------------------------------

  async function loadAgentTabs() {
    if (agentTabsLoaded) return;
    agentTabsLoaded = true;
    try {
      var state = await getState();
      var list = Array.isArray(state.agentTouchedTabs) ? state.agentTouchedTabs : [];
      for (var i = 0; i < list.length; i += 1) {
        var id = Number(list[i]);
        if (Number.isFinite(id) && id >= 0) agentTabs.add(Math.trunc(id));
      }
    } catch (_e) { /* storage unavailable: start empty */ }
  }

  var persistTimer = null;
  function persistAgentTabs() {
    if (persistTimer !== null) return;
    persistTimer = setTimeout(function () {
      persistTimer = null;
      var ids = Array.from(agentTabs).slice(-MAX_TRACKED_TABS * 4);
      setState({ agentTouchedTabs: ids }).catch(function () {});
    }, 400);
  }

  // Records that the agent touched `tabId`. Called from every tab-touching
  // handler in background.js so `isAgentTab` has a real ownership signal.
  function markAgentTab(tabId) {
    var id = Number(tabId);
    if (!Number.isFinite(id) || id < 0) return;
    id = Math.trunc(id);
    if (!agentTabs.has(id)) {
      agentTabs.add(id);
      while (agentTabs.size > MAX_TRACKED_TABS * 2) {
        var oldest = agentTabs.values().next().value;
        agentTabs.delete(oldest);
      }
    }
    persistAgentTabs();
  }

  async function isAgentTab(tabId) {
    await loadAgentTabs();
    var id = Number(tabId);
    if (!Number.isFinite(id)) return false;
    return agentTabs.has(Math.trunc(id));
  }

  function forgetTab(tabId) {
    var id = Number(tabId);
    agentTabs.delete(id);
    epochCache.delete(id);
    snapshots.delete(id);
    ensuredAt.delete(id);
    persistAgentTabs();
    var pending = waiters.get(id);
    if (pending) {
      waiters.delete(id);
      for (var i = 0; i < pending.length; i += 1) {
        try { clearTimeout(pending[i].timer); } catch (_e) { /* ignore */ }
        pending[i].resolve(null);
      }
    }
    chrome.storage.session.remove(EPOCH_KEY_PREFIX + id).catch(function () {});
  }

  // -------------------------------------------------------------------------
  // URL / epoch bookkeeping
  // -------------------------------------------------------------------------

  function isInjectableUrl(url) {
    var raw = String(url || '');
    if (!raw) return false;
    if (!/^(https?|file):/i.test(raw)) return false;
    if (/^https?:\/\/(chromewebstore\.google\.com|chrome\.google\.com\/webstore)/i.test(raw)) return false;
    return true;
  }

  async function readEpoch(tabId) {
    if (epochCache.has(tabId)) return epochCache.get(tabId);
    try {
      var key = EPOCH_KEY_PREFIX + tabId;
      var stored = await chrome.storage.session.get([key]);
      var value = Number(stored[key]);
      if (Number.isFinite(value) && value > 0) {
        epochCache.set(tabId, Math.trunc(value));
        return Math.trunc(value);
      }
    } catch (_e) { /* fall through */ }
    return 0;
  }

  async function writeEpoch(tabId, epoch) {
    epochCache.set(tabId, epoch);
    try {
      var patch = {};
      patch[EPOCH_KEY_PREFIX + tabId] = epoch;
      await chrome.storage.session.set(patch);
    } catch (_e) { /* best effort; the cache still holds it */ }
    return epoch;
  }

  // Allocates (and persists) the next epoch for a tab; a tab with no epoch yet
  // starts at 1.
  async function bumpEpoch(tabId) {
    var current = await readEpoch(tabId);
    var next = current > 0 ? current + 1 : 1;
    await writeEpoch(tabId, next);
    snapshots.delete(tabId);
    return next;
  }

  // -------------------------------------------------------------------------
  // Content-script liveness
  // -------------------------------------------------------------------------

  function pingObserver(tabId) {
    return new Promise(function (resolve) {
      var settled = false;
      var timer = setTimeout(function () {
        if (settled) return;
        settled = true;
        resolve(null);
      }, 800);
      try {
        chrome.tabs.sendMessage(tabId, { type: 'gerald:observer/ping' }, function (response) {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          // touch lastError so Chrome does not log an unchecked error
          void chrome.runtime.lastError;
          resolve(response && response.ok ? response : null);
        });
      } catch (_e) {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(null);
      }
    });
  }

  function sendToObserver(tabId, message) {
    return new Promise(function (resolve) {
      try {
        chrome.tabs.sendMessage(tabId, message, function (response) {
          void chrome.runtime.lastError;
          resolve(response || null);
        });
      } catch (_e) {
        resolve(null);
      }
    });
  }

  // The single liveness gate: ping first (cheap, no injection), inject on miss.
  async function ensureObserver(tabId) {
    var id = Number(tabId);
    if (!Number.isFinite(id)) {
      throw makeObsError('invalid_tab', 'tab_id is required to observe a page');
    }
    id = Math.trunc(id);
    if (!(await isAgentTab(id))) {
      throw makeObsError(
        'not_agent_tab',
        'tab ' + id + ' is not an agent-owned tab; Gerald only observes tabs it opened or was given',
        { reason: 'not_agent_tab', tab_id: id },
      );
    }
    var tab;
    try {
      tab = await chrome.tabs.get(id);
    } catch (_e) {
      throw makeObsError('tab_not_found', 'tab ' + id + ' does not exist', { tab_id: id });
    }
    var url = (tab && (tab.url || tab.pendingUrl)) || '';
    if (!isInjectableUrl(url)) {
      throw makeObsError(
        'observe_unavailable',
        'this page cannot be observed (' + (url || 'unknown url') + ')',
        { reason: 'observe_unavailable', tab_id: id, url: redactUrl(url) },
      );
    }

    var epoch = await readEpoch(id);
    var pong = await pingObserver(id);
    if (!pong) {
      // Not live: inject (the script is idempotent, so a race is harmless).
      try {
        await withTimeout(
          chrome.scripting.executeScript({
            target: { tabId: id },
            world: 'ISOLATED',
            files: [OBSERVER_FILE],
          }),
          5000,
          'page_script_timeout',
          { sent: false, may_have_run: false },
        );
      } catch (err) {
        if (err && err.code) throw err;
        throw makeObsError(
          'observe_unavailable',
          'could not inject the observer: ' + String(err && err.message ? err.message : err),
          { reason: 'inject_failed', tab_id: id },
        );
      }
      if (epoch <= 0) epoch = await bumpEpoch(id, true);
      var ack = await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: epoch, reset: true });
      pong = ack && ack.ok ? { ok: true, epoch: ack.epoch, seq: ack.seq } : await pingObserver(id);
      if (!pong) {
        throw makeObsError('observe_unavailable', 'the observer did not answer after injection', {
          reason: 'observer_unresponsive',
          tab_id: id,
        });
      }
    } else {
      // Adopt the worker's epoch. A worker restart loses only the in-memory
      // cache; the persisted session epoch is re-read above.
      if (epoch <= 0) epoch = Number(pong.epoch) || (await bumpEpoch(id, true));
      if (Number(pong.epoch) !== epoch || Number(pong.epoch) <= 0) {
        var synced = await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: epoch, reset: false });
        if (!synced || !synced.ok) {
          // A mismatched epoch means the maps must be rebuilt for this epoch.
          await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: epoch, reset: true });
        }
      }
    }
    ensuredAt.set(id, Date.now());
    return { tab: tab, epoch: epoch };
  }

  // -------------------------------------------------------------------------
  // Snapshot store + waiters
  // -------------------------------------------------------------------------

  function normalizeSnapshot(tabId, raw) {
    var snap = raw && typeof raw === 'object' ? raw : {};
    var elements = Array.isArray(snap.elements) ? snap.elements : [];
    var viewport = snap.viewport && typeof snap.viewport === 'object' ? snap.viewport : {};
    var scroll = snap.scroll && typeof snap.scroll === 'object' ? snap.scroll : {};
    return {
      tabId: tabId,
      url: redactUrl(snap.url || ''),
      title: String(snap.title || '').slice(0, 200),
      epoch: Number(snap.epoch) || 0,
      seq: Number(snap.seq) || 0,
      ts: Number(snap.ts) || Date.now(),
      viewport: {
        w: Math.round(Number(viewport.w) || 0),
        h: Math.round(Number(viewport.h) || 0),
        dpr: Number(viewport.dpr) || 1,
      },
      scroll: {
        x: Math.round(Number(scroll.x) || 0),
        y: Math.round(Number(scroll.y) || 0),
        maxY: Math.round(Number(scroll.maxY) || 0),
      },
      elementCount: elements.length,
      truncated: snap.truncated === true,
      candidates: Number(snap.candidates) || 0,
      framesSkipped: Number(snap.framesSkipped) || 0,
      epochReset: snap.epochReset === true,
      elements: elements,
    };
  }

  function ingestSnapshot(tabId, raw) {
    var id = Math.trunc(Number(tabId));
    if (!Number.isFinite(id)) return null;
    var snap = normalizeSnapshot(id, raw);
    snapshots.set(id, snap);
    while (snapshots.size > MAX_TRACKED_TABS) {
      var oldest = snapshots.keys().next().value;
      if (oldest === id) break;
      snapshots.delete(oldest);
    }
    resolveWaiters(id, snap);
    return snap;
  }

  function resolveWaiters(tabId, snap) {
    var pending = waiters.get(tabId);
    if (!pending) return;
    waiters.delete(tabId);
    for (var i = 0; i < pending.length; i += 1) {
      try { clearTimeout(pending[i].timer); } catch (_e) { /* ignore */ }
      pending[i].resolve(snap);
    }
  }

  function waitForChange(tabId, waitMs) {
    var ms = Math.max(0, Math.min(WAIT_MS_CAP, Number(waitMs) || 0));
    if (ms <= 0) return Promise.resolve(null);
    return new Promise(function (resolve) {
      var entry = { resolve: resolve, timer: null };
      entry.timer = setTimeout(function () {
        var pending = waiters.get(tabId);
        if (pending) {
          var idx = pending.indexOf(entry);
          if (idx >= 0) pending.splice(idx, 1);
          if (pending.length === 0) waiters.delete(tabId);
        }
        resolve(null);
      }, ms);
      var list = waiters.get(tabId);
      if (!list) {
        list = [];
        waiters.set(tabId, list);
      }
      list.push(entry);
    });
  }

  // -------------------------------------------------------------------------
  // Public API: observe
  // -------------------------------------------------------------------------

  function parseSince(since) {
    var raw = String(since === undefined || since === null ? '' : since).trim();
    if (!raw) return null;
    var m = /^(\d+):(\d+)$/.exec(raw);
    if (!m) return { invalid: true };
    return { epoch: Number(m[1]), seq: Number(m[2]) };
  }

  function cursorOf(snap) {
    return snap.epoch + ':' + snap.seq;
  }

  function projectSnapshot(snap, options) {
    var opts = options || {};
    var out = {
      tabId: snap.tabId,
      url: snap.url,
      title: snap.title,
      epoch: snap.epoch,
      seq: snap.seq,
      cursor: cursorOf(snap),
      ts: snap.ts,
      viewport: snap.viewport,
      scroll: snap.scroll,
      elementCount: snap.elementCount,
      truncated: snap.truncated,
      framesSkipped: snap.framesSkipped,
      epochReset: snap.epochReset === true,
    };
    if (opts.includeElements !== false) out.elements = snap.elements;
    if (opts.changed !== undefined) out.changed = opts.changed;
    if (opts.note) out.note = opts.note;
    return out;
  }

  async function flushTab(tabId, maxElements) {
    var ensured = await ensureObserver(tabId);
    var response = await sendToObserver(tabId, {
      type: 'gerald:observer/flush',
      max_elements: maxElements,
    });
    if (!response || !response.ok || !response.snapshot) {
      // Fall back to the last ingested snapshot if the flush failed.
      var cached = snapshots.get(ensured.tab.id);
      if (cached) return { ensured: ensured, snapshot: cached, fresh: false };
      throw makeObsError('observe_unavailable', 'the observer did not return a snapshot', {
        reason: response && response.reason ? String(response.reason) : 'no_snapshot',
        tab_id: ensured.tab.id,
      });
    }
    var snap = ingestSnapshot(ensured.tab.id, response.snapshot);
    // Patch the URL/title from the tab itself when the page gave nothing.
    if (!snap.url && ensured.tab && ensured.tab.url) snap.url = redactUrl(ensured.tab.url);
    if (!snap.title && ensured.tab && ensured.tab.title) snap.title = String(ensured.tab.title).slice(0, 200);
    return { ensured: ensured, snapshot: snap, fresh: true };
  }

  async function observeOne(tabId, args) {
    var params = args && typeof args === 'object' ? args : {};
    var maxElements = clampInt(params.max_elements, 1, MAX_ELEMENTS_CAP, MAX_ELEMENTS_DEFAULT);
    var since = parseSince(params.since);
    if (since && since.invalid) {
      throw makeObsError('invalid_since', 'since must look like "<epoch>:<seq>"');
    }
    var sinceEpochRaw = params.since_epoch;
    var sinceEpoch = sinceEpochRaw === undefined || sinceEpochRaw === null
      ? null
      : Number(sinceEpochRaw);
    if (sinceEpoch !== null && !Number.isFinite(sinceEpoch)) {
      throw makeObsError('invalid_since', 'since_epoch must be an integer epoch');
    }

    var waitMs = clampInt(params.wait_ms, 0, WAIT_MS_CAP, 0);
    var first = await flushTab(tabId, maxElements);
    var snap = first.snapshot;
    var out;

    var cursorSame = since && since.epoch === snap.epoch && since.seq === snap.seq;
    var epochSame = sinceEpoch !== null && sinceEpoch === snap.epoch;

    if (cursorSame || epochSame) {
      if (waitMs > 0) {
        var changedSnap = await waitForChange(tabId, waitMs);
        if (changedSnap && !(changedSnap.epoch === snap.epoch && changedSnap.seq === snap.seq)) {
          snap = changedSnap;
          out = projectSnapshot(snap, { changed: true });
        } else {
          out = projectSnapshot(snap, { includeElements: false, changed: false });
          out.note = 'no change within ' + waitMs + ' ms';
        }
      } else {
        out = projectSnapshot(snap, { includeElements: false, changed: false });
      }
    } else {
      out = projectSnapshot(snap, { changed: true });
      if (since && since.epoch !== snap.epoch) out.reset = true;
      if (sinceEpoch !== null && sinceEpoch !== snap.epoch) out.reset = true;
    }
    out.fresh = first.fresh;
    if (params.silent === true) out.silent = true;
    return out;
  }

  // Picks the tab `browser_observe` should read when the caller sent no tab_id.
  // Deliberately does NOT mark the tab: observing a tab the agent never touched
  // must report `not_agent_tab` (privacy contract), not silently adopt it.
  async function defaultTabId() {
    try {
      var own = await getOwnTabs();
      if (own.length > 0) {
        var activeOwn = own.find(function (t) { return t.active; });
        if (activeOwn) return activeOwn.id;
        return own[0].id;
      }
    } catch (_e) { /* fall through */ }
    try {
      var query = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
      if (query.length > 0) return query[0].id;
    } catch (_e) { /* fall through */ }
    return null;
  }

  async function observe(args) {
    var params = args && typeof args === 'object' ? args : {};
    var scope = String(params.scope || 'tab').toLowerCase();

    if (scope === 'all') {
      await loadAgentTabs();
      var ids = Array.from(agentTabs);
      if (params.tab_id !== undefined && params.tab_id !== null) {
        var only = Number(params.tab_id);
        if (Number.isFinite(only)) ids = [Math.trunc(only)];
      }
      var tabs = [];
      var errors = [];
      for (var i = 0; i < ids.length; i += 1) {
        try {
          tabs.push(await observeOne(ids[i], params));
        } catch (err) {
          errors.push({
            tabId: ids[i],
            code: err && err.code ? err.code : 'observe_failed',
            message: String(err && err.message ? err.message : err),
          });
        }
      }
      return { scope: 'all', tabCount: tabs.length, tabs: tabs, errors: errors };
    }

    var tabId = null;
    if (params.tab_id !== undefined && params.tab_id !== null) {
      var requested = Number(params.tab_id);
      if (!Number.isFinite(requested)) {
        throw makeObsError('invalid_tab', 'tab_id must be a number');
      }
      tabId = Math.trunc(requested);
    } else {
      tabId = await defaultTabId();
    }
    if (tabId === null || tabId === undefined) {
      throw makeObsError('no_active_tab', 'no browser tab to observe');
    }
    var projected = await observeOne(tabId, params);
    projected.scope = 'tab';
    return projected;
  }

  // -------------------------------------------------------------------------
  // Public API: ref resolution for actions
  // -------------------------------------------------------------------------

  async function resolveForAction(tabId, ref, action) {
    var ensured = await ensureObserver(tabId);
    var response = await sendToObserver(ensured.tab.id, {
      type: 'gerald:observer/resolve',
      ref: String(ref || ''),
      action: String(action || 'click'),
    });
    if (!response || typeof response !== 'object') {
      throw makeObsError('observe_unavailable', 'the observer did not answer the ref lookup', {
        reason: 'observer_unresponsive',
        tab_id: ensured.tab.id,
      });
    }
    if (response.ok !== true) {
      var reason = String(response.reason || 'unknown_ref');
      throw makeObsError(
        'stale_ref',
        'ref ' + String(ref) + ' is stale: ' + reason + '. Call browser_observe to get fresh refs.',
        { reason: reason, ref: String(ref), tab_id: ensured.tab.id, detail: { reason: reason } },
      );
    }
    // Anything that resolves also counts as a page-changing interaction.
    var pending = snapshots.get(ensured.tab.id);
    if (pending) pending.stale = true;
    return response;
  }

  // -------------------------------------------------------------------------
  // Lifecycle hooks (wired top-level in background.js)
  // -------------------------------------------------------------------------

  async function adoptTab(tabId) {
    var id = Math.trunc(Number(tabId));
    if (!Number.isFinite(id)) return null;
    var epoch = await readEpoch(id);
    if (epoch <= 0) epoch = await bumpEpoch(id, true);
    await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: epoch, reset: false });
    return epoch;
  }

  async function onReady(tabId) {
    return adoptTab(tabId);
  }

  async function onEpochBumpRequest(tabId) {
    var id = Math.trunc(Number(tabId));
    if (!Number.isFinite(id)) return null;
    var epoch = await bumpEpoch(id, true);
    await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: epoch, reset: true });
    return epoch;
  }

  // A document replacement (full navigation) or a SPA URL change invalidates
  // every ref handed out for the previous document.
  async function onNavigated(details) {
    if (!details || typeof details.tabId !== 'number') return;
    if (details.tabId < 0) return;
    if (details.frameId !== undefined && details.frameId !== 0) return;
    var id = details.tabId;
    if (!(await isAgentTab(id))) return;
    snapshots.delete(id);
    var epoch = await readEpoch(id);
    if (epoch > 0) {
      await writeEpoch(id, epoch + 1);
    }
    // The content script is gone on a cross-document navigation; the next
    // observe re-injects it (and adopts the bumped epoch there).
    if (details.url && isInjectableUrl(details.url)) {
      var pong = await pingObserver(id);
      if (pong) await sendToObserver(id, { type: 'gerald:observer/set-epoch', epoch: (await readEpoch(id)) || 1, reset: true });
    }
  }

  function onTabRemoved(tabId) {
    forgetTab(tabId);
  }

  function onSnapshotMessage(message, sender) {
    if (!sender || !sender.tab || typeof sender.tab.id !== 'number') return;
    if (!agentTabs.has(sender.tab.id)) return; // never store data for foreign tabs
    ingestSnapshot(sender.tab.id, message.snapshot);
  }

  function liveTabIds() {
    return Array.from(snapshots.keys());
  }

  function observedTabCount() {
    return snapshots.size;
  }

  global.GeraldObserverHost = {
    OBSERVER_FILE: OBSERVER_FILE,
    MAX_ELEMENTS_DEFAULT: MAX_ELEMENTS_DEFAULT,
    MAX_ELEMENTS_CAP: MAX_ELEMENTS_CAP,
    WAIT_MS_CAP: WAIT_MS_CAP,
    loadAgentTabs: loadAgentTabs,
    markAgentTab: markAgentTab,
    isAgentTab: isAgentTab,
    isInjectableUrl: isInjectableUrl,
    ensureObserver: ensureObserver,
    observe: observe,
    resolveForAction: resolveForAction,
    onReady: onReady,
    onEpochBumpRequest: onEpochBumpRequest,
    onNavigated: onNavigated,
    onTabRemoved: onTabRemoved,
    onSnapshotMessage: onSnapshotMessage,
    adoptTab: adoptTab,
    liveTabIds: liveTabIds,
    observedTabCount: observedTabCount,
    _internal: {
      readEpoch: readEpoch,
      writeEpoch: writeEpoch,
      bumpEpoch: bumpEpoch,
      ingestSnapshot: ingestSnapshot,
      parseSince: parseSince,
      normalizeSnapshot: normalizeSnapshot,
    },
  };
})(typeof self !== 'undefined' ? self : this);
