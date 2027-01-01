// Gerald Browser Bridge - MV3 service worker.
//
// Owns the offscreen document (WebSocket client), validates message senders,
// tracks Gerald-owned tabs + tab group, and executes the browser methods the
// local Python MCP daemon drives over the loopback bridge.
//
// Read-only page inspection runs through chrome.scripting with static
// functions (isolated world), so it never attaches the debugger and never
// needs eval. chrome.debugger/CDP is used only for screenshots, trusted
// input, and the explicitly opt-in browser_evaluate.
//
// Attribution: the offscreen-document + service-worker + chrome.debugger
// architecture, and the recovery pitfalls encoded here (debugger ghosting,
// bounded CDP calls, "sent: unknown" honesty for possibly-executed actions)
// are adapted from agent360dev/browser-mcp (MIT licensed). The code below is
// Gerald-specific and speaks Gerald's own bridge protocol.

'use strict';

importScripts('config.js');

// Observer host (content/observer.js is injected on demand, see observer_host.js).
// Classic service worker: importScripts is synchronous and must stay at top level.
importScripts('observer_host.js');

const CFG = self.GERALD_CONFIG;
const LIMITS = CFG.limits;
const OFFSCREEN_PATH = 'offscreen.html';
const OFFSCREEN_TARGET = 'gerald-offscreen';
const DEFAULT_DEADLINE_MS = 20000;

const DEFAULT_STATE = {
  paused: false,
  evalEnabled: false,
  connection: 'disconnected',
  bridgeVersion: null,
  ownTabs: [],
  groupId: null,
  // Dedicated browser window Gerald isolates its own tabs into. Validated
  // live against chrome.windows on every use so a closed window or a
  // service-worker restart can never leave a stale id pointing at a window
  // that is now the user's.
  geraldWindowId: null,
  // Bounded record of the last workspace_arrange (window ids + previous
  // bounds) used by restore_windows and for reporting.
  lastArrangement: null,
  // Id of the dedicated SILENT window (a minimized normal window that holds
  // every tab created while the daemon asked for `silent: true`). Validated
  // live against chrome.windows on every use and cleared when the user closes
  // it, exactly like geraldWindowId.
  silentWindowId: null,
  // Tab ids the agent has actually touched (opened, navigated, read, clicked).
  // The realtime observer (observer_host.js) is injected ONLY into these tabs:
  // Gerald never reads the user's own browsing. Persisted in storage.session so
  // a service-worker restart does not orphan ownership.
  agentTouchedTabs: [],
};

// ---------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------

function clampInt(value, min, max, fallback) {
  const n = Number(value);
  if (!Number.isFinite(n)) return fallback;
  return Math.max(min, Math.min(max, Math.trunc(n)));
}

function truncate(text, maxChars) {
  const str = typeof text === 'string' ? text : String(text == null ? '' : text);
  if (str.length <= maxChars) return { text: str, truncated: false, total_chars: str.length };
  return { text: str.slice(0, maxChars), truncated: true, total_chars: str.length };
}

// URLs reported back to the daemon never carry obvious secrets.
function redactUrl(rawUrl) {
  let out = String(rawUrl || '');
  try {
    const u = new URL(out);
    // `pair` covers Gerald's own one-time pairing code parameter
    // (?gerald-pair=<code>) so it can never reach a tool result.
    const sensitive = /token|key|secret|password|passwd|pwd|auth|session|sig|signature|pair|code/i;
    for (const k of Array.from(u.searchParams.keys())) {
      if (sensitive.test(k)) u.searchParams.set(k, '***');
    }
    u.hash = '';
    out = u.toString();
  } catch (_e) {
    // about:blank, data:, chrome:// and friends - keep as-is
  }
  return truncate(out, 2048).text;
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function makeError(code, message, extra) {
  return Object.assign({ code: code, message: message || code }, extra || {});
}

function withTimeout(promise, ms, code, extra) {
  let timer = null;
  const timeout = new Promise((_resolve, reject) => {
    timer = setTimeout(() => reject(makeError(code || 'timeout', 'deadline exceeded', extra)), ms);
  });
  return Promise.race([promise, timeout]).finally(function () {
    if (timer) clearTimeout(timer);
  });
}

// ---------------------------------------------------------------------------
// State + settings (chrome.storage.session survives service-worker eviction)
// ---------------------------------------------------------------------------

async function getState() {
  const stored = await chrome.storage.session.get(['geraldState']);
  const state = Object.assign({}, DEFAULT_STATE, stored.geraldState || {});
  if (!Array.isArray(state.ownTabs)) state.ownTabs = [];
  return state;
}

async function setState(patch) {
  const current = await getState();
  const next = Object.assign({}, current, patch);
  await chrome.storage.session.set({ geraldState: next });
  return next;
}

async function getSettings() {
  const stored = await chrome.storage.local.get(['geraldSettings']);
  return Object.assign(
    { token: '', port: CFG.defaultPort, autoConnect: true },
    stored.geraldSettings || {},
  );
}

// ---------------------------------------------------------------------------
// Offscreen document lifecycle
// ---------------------------------------------------------------------------

async function hasOffscreenDocument() {
  if (!chrome.runtime.getContexts) return false;
  const contexts = await chrome.runtime.getContexts({
    contextTypes: ['OFFSCREEN_DOCUMENT'],
    documentUrls: [chrome.runtime.getURL(OFFSCREEN_PATH)],
  });
  return contexts.length > 0;
}

let creatingOffscreen = null;

async function ensureOffscreenDocument() {
  if (await hasOffscreenDocument()) return;
  if (creatingOffscreen) {
    await creatingOffscreen;
    return;
  }
  creatingOffscreen = (async function () {
    try {
      await chrome.offscreen.createDocument({
        url: OFFSCREEN_PATH,
        reasons: ['WORKERS'],
        justification: 'Gerald bridge keeps a loopback WebSocket to the local MCP daemon.',
      });
    } catch (err) {
      const msg = String(err && err.message ? err.message : err);
      if (!/single offscreen|already/i.test(msg)) throw err;
    } finally {
      creatingOffscreen = null;
    }
  })();
  await creatingOffscreen;
}

async function notifyOffscreen(payload) {
  try {
    await chrome.runtime.sendMessage(Object.assign({ target: OFFSCREEN_TARGET }, payload));
  } catch (_e) {
    // offscreen may not be alive yet; the keepalive alarm retries
  }
}

// ---------------------------------------------------------------------------
// chrome.debugger helpers (trusted input / screenshots / evaluate only)
// ---------------------------------------------------------------------------

// Refcounted debugger sessions.
//
// Every routine input action (click/type/key/scroll) is dispatched from the
// page (chrome.scripting) so the "started debugging this browser" infobar never
// appears. CDP is attached only where it is genuinely required, and it is
// attached per operation: acquire -> send -> release -> detach, so the banner
// disappears as soon as the call answers. The only persistent attachments are
// the console/network readers (they need a live event stream: CDP has no
// history replay), and they are documented as the one banner-bearing feature.
//
//   ops        : Set of per-operation tokens (released in `finally`)
//   persistent : Set of feature names ('console' | 'network') held until the
//                session is reset or the tab goes away
// The debugger stays attached while ops.size + persistent.size > 0.
const cdpSessions = new Map(); // tabId -> {ops: Set, persistent: Set, attachedAt}
// Kept for compatibility with the rest of the worker: membership mirrors the
// keys of cdpSessions (never set independently).
const debuggerAttached = new Set();
const CDP_OP_LEAK_MS = 60000;

// Bounded diagnostics ring buffer (event names + tiny scalars only; never a
// token, never page content). Persisted in chrome.storage.session so the popup
// and the daemon can inspect the last reconnect cycle after the fact.
const BRIDGE_LOG_MAX = 100;
let bridgeLog = [];
let bridgeLogPersistTimer = null;

function logBridgeEvent(src, ev, detail) {
  bridgeLog.push({
    t: Date.now(),
    src: String(src || 'sw'),
    ev: String(ev || ''),
    detail: detail === undefined || detail === null ? null : String(detail).slice(0, 80),
  });
  while (bridgeLog.length > BRIDGE_LOG_MAX) bridgeLog.shift();
  if (bridgeLogPersistTimer) return;
  bridgeLogPersistTimer = setTimeout(function () {
    bridgeLogPersistTimer = null;
    const patch = { geraldBridgeLog: bridgeLog.slice(-BRIDGE_LOG_MAX) };
    chrome.storage.session.set(patch).catch(function () {});
  }, 500);
}

function cdpIsAttached(tabId) {
  const entry = cdpSessions.get(Math.trunc(Number(tabId)));
  return !!(entry && (entry.ops.size > 0 || entry.persistent.size > 0));
}

async function cdpAttachRaw(tabId) {
  try {
    await withTimeout(
      chrome.debugger.attach({ tabId: tabId }, '1.3'),
      5000,
      'debugger_attach_timeout',
      { sent: false },
    );
  } catch (err) {
    const msg = String(err && err.message ? err.message : err);
    // A previous worker instance may still hold the attachment; that is fine.
    if (/already attached/i.test(msg)) return;
    if (err && err.code) throw err;
    throw makeError(
      'debugger_attach_failed',
      'cannot attach the debugger (is DevTools open on this tab?): ' + msg,
      { sent: false },
    );
  }
}

// Acquire a CDP hold on `tabId`. `kind` is 'op' (per-operation, refcounted) or a
// persistent feature name ('console' | 'network'). Idempotent double-acquire of a
// persistent feature is a no-op.
async function cdpAcquire(tabId, kind) {
  const id = Math.trunc(Number(tabId));
  const feature = typeof kind === 'string' && kind !== '' && kind !== 'op' ? kind : null;
  let entry = cdpSessions.get(id);
  if (entry && feature && entry.persistent.has(feature)) return { kind: feature, tabId: id, timer: null };
  if (!entry) {
    await cdpAttachRaw(id);
    entry = { ops: new Set(), persistent: new Set(), attachedAt: Date.now() };
    cdpSessions.set(id, entry);
    logBridgeEvent('sw', 'cdp_attach', 'tab=' + id);
  }
  debuggerAttached.add(id);
  if (feature) {
    entry.persistent.add(feature);
    return { kind: feature, tabId: id, timer: null };
  }
  const token = { kind: 'op', tabId: id, timer: null };
  entry.ops.add(token);
  // Leak guard: an op that forgot to release is force-released after 60 s.
  token.timer = setTimeout(function () {
    const live = cdpSessions.get(id);
    if (live && live.ops.has(token)) {
      logBridgeEvent('sw', 'cdp_leak', 'tab=' + id);
      cdpRelease(id, token).catch(function () {});
    }
  }, CDP_OP_LEAK_MS);
  return token;
}

async function cdpRelease(tabId, token) {
  const id = Math.trunc(Number(tabId));
  const entry = cdpSessions.get(id);
  if (!entry) return;
  if (token && typeof token === 'object') {
    if (token.timer) {
      clearTimeout(token.timer);
      token.timer = null;
    }
    if (token.kind === 'op') entry.ops.delete(token);
    else entry.persistent.delete(token.kind);
  }
  if (entry.ops.size === 0 && entry.persistent.size === 0) {
    cdpSessions.delete(id);
    debuggerAttached.delete(id);
    try {
      await withTimeout(chrome.debugger.detach({ tabId: id }), 4000, 'debugger_detach_timeout', { sent: false });
      logBridgeEvent('sw', 'cdp_detach', 'tab=' + id);
    } catch (_e) {
      // already detached / tab gone
    }
  }
}

// Run `fn` with a per-operation CDP hold and always release it.
async function withCdp(tabId, fn) {
  const token = await cdpAcquire(tabId, 'op');
  try {
    return await fn();
  } finally {
    await cdpRelease(tabId, token);
  }
}

// Hold a persistent CDP feature (console / network event streams).
async function cdpHoldFeature(tabId, feature) {
  const token = await cdpAcquire(tabId, feature);
  try {
    if (feature === 'console') {
      await cdpSend(tabId, 'Runtime.enable', {}, 4000);
    } else if (feature === 'network') {
      await cdpSend(tabId, 'Network.enable', {}, 4000);
    }
  } catch (_e) {
    // The domain did not enable: drop the hold so the banner never sticks.
    await cdpRelease(tabId, token);
    throw makeError('debugger_domain_failed', 'could not enable the ' + feature + ' CDP domain', {
      sent: false,
    });
  }
  return token;
}

// Explicit teardown for a tab (session close / navigation): drops every hold.
async function cdpDetach(tabId) {
  const id = Math.trunc(Number(tabId));
  const entry = cdpSessions.get(id);
  if (!entry) {
    debuggerAttached.delete(id);
    try { await chrome.debugger.detach({ tabId: id }); } catch (_e) { /* not attached */ }
    return;
  }
  entry.ops.forEach(function (token) {
    if (token && token.timer) clearTimeout(token.timer);
  });
  entry.ops.clear();
  entry.persistent.clear();
  await cdpRelease(id, null);
}

function cdpSend(tabId, method, params, deadlineMs) {
  const budget = clampInt(deadlineMs, 1000, 30000, 10000);
  // A stalled CDP call rejects with sent:'unknown' / may_have_run:true so the
  // caller never blindly re-sends an action that may already have happened.
  return withTimeout(
    chrome.debugger.sendCommand({ tabId: tabId }, method, params || {}),
    budget,
    'cdp_timeout',
    { sent: 'unknown', may_have_run: true },
  ).catch(function (err) {
    const msg = String(err && err.message ? err.message : err);
    if (/not attached|detached|no tab with given id|target closed/i.test(msg)) {
      // The user cancelled the infobar / the tab closed mid-operation.
      cdpSessions.delete(Math.trunc(Number(tabId)));
      debuggerAttached.delete(Math.trunc(Number(tabId)));
      throw makeError('debugger_detached', 'the debugger session ended mid-operation: ' + msg, {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    throw err;
  });
}

chrome.debugger.onDetach.addListener(function (source) {
  if (!source || typeof source.tabId !== 'number') return;
  const id = Math.trunc(source.tabId);
  const entry = cdpSessions.get(id);
  if (entry) {
    entry.ops.forEach(function (token) {
      if (token && token.timer) clearTimeout(token.timer);
    });
    entry.ops.clear();
    entry.persistent.clear();
    cdpSessions.delete(id);
  }
  debuggerAttached.delete(id);
  logBridgeEvent('sw', 'debugger_detached', 'tab=' + id);
});

chrome.tabs.onRemoved.addListener(async function (tabId) {
  debuggerAttached.delete(tabId);
  cdpSessions.delete(tabId);
  const state = await getState();
  const ownTabs = state.ownTabs.filter(function (t) { return t.tabId !== tabId; });
  const touched = (state.agentTouchedTabs || []).filter(function (id) { return id !== tabId; });
  const patch = {};
  if (ownTabs.length !== state.ownTabs.length) patch.ownTabs = ownTabs;
  if (touched.length !== (state.agentTouchedTabs || []).length) patch.agentTouchedTabs = touched;
  if (Object.keys(patch).length > 0) await setState(patch);
});

// Console / network buffers fed by debugger events (bounded, redacted).
const consoleBuffer = [];
const networkBuffer = [];

chrome.debugger.onEvent.addListener(function (source, method, params) {
  if (method === 'Runtime.consoleAPICalled' && params) {
    const text = (params.args || [])
      .map(function (a) { return a.value !== undefined ? String(a.value) : String(a.type); })
      .join(' ')
      .slice(0, 300);
    consoleBuffer.push({ tabId: source.tabId, type: params.type || 'log', text: text, ts: Date.now() });
    if (consoleBuffer.length > 200) consoleBuffer.shift();
  }
  if (method === 'Network.requestWillBeSent' && params && params.request) {
    networkBuffer.push({
      tabId: source.tabId,
      method: params.request.method || 'GET',
      url: redactUrl(params.request.url),
      ts: Date.now(),
    });
    if (networkBuffer.length > 200) networkBuffer.shift();
  }
});

// ---------------------------------------------------------------------------
// Gerald-owned tabs + tab group
// ---------------------------------------------------------------------------

async function registerOwnTab(tab) {
  const state = await getState();
  const ownTabs = state.ownTabs.filter(function (t) { return t.tabId !== tab.id; });
  ownTabs.push({ tabId: tab.id, windowId: tab.windowId });
  await setState({ ownTabs: ownTabs });
  markAgentTab(tab.id);
  try {
    if (state.groupId != null) {
      await chrome.tabs.group({ groupId: state.groupId, tabIds: [tab.id] });
    } else {
      throw new Error('no group yet');
    }
  } catch (_e) {
    try {
      const groupId = await chrome.tabs.group({ tabIds: [tab.id] });
      await chrome.tabGroups.update(groupId, { title: 'Gerald', color: 'blue' });
      await setState({ groupId: groupId });
    } catch (_e2) {
      // grouping is cosmetic; never fail a tool call for it
    }
  }
}

async function getOwnTabs() {
  const state = await getState();
  const live = [];
  for (const entry of state.ownTabs) {
    try {
      live.push(await chrome.tabs.get(entry.tabId));
    } catch (_e) {
      // tab went away
    }
  }
  if (live.length !== state.ownTabs.length) {
    await setState({
      ownTabs: live.map(function (t) { return { tabId: t.id, windowId: t.windowId }; }),
    });
  }
  return live;
}

// Re-adopt Gerald's tab group after a service-worker restart: the group may
// have been dissolved while the tracked tabs are still alive.
async function ensureGroupAdopted() {
  const state = await getState();
  const own = await getOwnTabs();
  if (own.length === 0) return;
  if (state.groupId != null) {
    try {
      await chrome.tabGroups.get(state.groupId);
      return;
    } catch (_e) {
      await setState({ groupId: null });
    }
  }
  try {
    const groupId = await chrome.tabs.group({ tabIds: own.map(function (t) { return t.id; }) });
    await chrome.tabGroups.update(groupId, { title: 'Gerald', color: 'blue' });
    await setState({ groupId: groupId });
  } catch (_e) {
    // cosmetic
  }
}

// Record that the agent touched this tab. The observer is injected only into
// tabs in this set (privacy contract), and the set is persisted so a worker
// restart does not orphan ownership.
function markAgentTab(tabId) {
  try {
    GeraldObserverHost.markAgentTab(tabId);
  } catch (_e) {
    // observer host unavailable: ownership is cosmetic for non-observer paths
  }
}

async function resolveTab(params) {
  if (params && typeof params.tab_id === 'number') {
    try {
      const tab = await chrome.tabs.get(params.tab_id);
      markAgentTab(tab.id);
      return tab;
    } catch (_e) {
      throw makeError('tab_not_found', 'tab ' + params.tab_id + ' does not exist', { sent: false });
    }
  }
  if (wantSilent(params)) {
    // Silent mode never falls back to the user's active tab: either the silent
    // window has a tab of its own, or the command is refused honestly.
    const silentTab = await silentFallbackTab();
    if (silentTab) return silentTab;
    throw silentUnsupported('no silent tab is open; pass tab_id or open one with silent:true');
  }
  const own = await getOwnTabs();
  if (own.length > 0) {
    const active = own.find(function (t) { return t.active; });
    const chosen = active || own[0];
    markAgentTab(chosen.id);
    return chosen;
  }
  const query = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (query.length > 0) {
    markAgentTab(query[0].id);
    return query[0];
  }
  throw makeError('no_active_tab', 'no browser tab is available', { sent: false });
}

function tabSummary(tab, owned) {
  return {
    id: tab.id,
    windowId: tab.windowId,
    title: truncate(tab.title || '', 300).text,
    url: redactUrl(tab.url || tab.pendingUrl || ''),
    active: !!tab.active,
    pinned: !!tab.pinned,
    status: tab.status || 'unknown',
    geraldOwned: !!owned,
  };
}

// ---------------------------------------------------------------------------
// Bounded window/tab geometry helpers
//
// Everything reported out of the extension is a bounded number or a short
// redacted string: never page text, selectors, URLs with secrets or HTML.
// Chrome window bounds are screen pixels (see chrome.windows docs), and the
// `minimized` / `maximized` / `fullscreen` states may not be combined with
// bounds in chrome.windows.update - normalizeWindowUpdate enforces that.
// ---------------------------------------------------------------------------

// Largest plausible screen coordinate; keeps reported points bounded even if
// a page lies about its metrics.
const MAX_SCREEN_COORD = 32768;
const MIN_WINDOW_SIZE = 200;
const MAX_WINDOW_SIZE = 20000;

function numOrNull(value) {
  const n = Number(value);
  return Number.isFinite(n) ? n : null;
}

function roundOrNull(value) {
  const n = numOrNull(value);
  return n === null ? null : Math.round(n);
}

function clampPoint(value) {
  const n = numOrNull(value);
  if (n === null) return null;
  return Math.max(0, Math.min(MAX_SCREEN_COORD, Math.round(n)));
}

// Numeric page/viewport metrics only. Self-contained (injected function).
function pageMetricsFn() {
  return {
    screenX: Number(window.screenX) || 0,
    screenY: Number(window.screenY) || 0,
    outerWidth: Number(window.outerWidth) || 0,
    outerHeight: Number(window.outerHeight) || 0,
    innerWidth: Number(window.innerWidth) || 0,
    innerHeight: Number(window.innerHeight) || 0,
    devicePixelRatio: Number(window.devicePixelRatio) || 1,
  };
}

async function readPageMetrics(tabId, deadlineMs) {
  try {
    const raw = await runInPage(tabId, pageMetricsFn, [], deadlineMs);
    if (!raw || typeof raw !== 'object') return null;
    const metrics = {
      screenX: numOrNull(raw.screenX),
      screenY: numOrNull(raw.screenY),
      outerWidth: numOrNull(raw.outerWidth),
      outerHeight: numOrNull(raw.outerHeight),
      innerWidth: numOrNull(raw.innerWidth),
      innerHeight: numOrNull(raw.innerHeight),
      devicePixelRatio: numOrNull(raw.devicePixelRatio),
    };
    if (metrics.screenX === null || metrics.screenY === null) return null;
    return metrics;
  } catch (_e) {
    // An unscriptable page (chrome://, PDF viewer, ...) simply has no metrics.
    return null;
  }
}

async function windowBoundsOf(windowId) {
  if (typeof windowId !== 'number' || windowId < 0) return null;
  try {
    const win = await chrome.windows.get(windowId);
    return win ? windowBoundsSummary(win) : null;
  } catch (_e) {
    return null;
  }
}

function windowBoundsSummary(win) {
  return {
    left: roundOrNull(win.left),
    top: roundOrNull(win.top),
    width: roundOrNull(win.width),
    height: roundOrNull(win.height),
  };
}

// Converts a resolved viewport point into a bounded screen point by combining
// the tab's own page metrics with its window bounds. Never throws: an
// unresolvable point is simply omitted so the caller keeps its honest result.
async function screenPointForTab(tab, viewportX, viewportY, deadlineMs) {
  const vx = numOrNull(viewportX);
  const vy = numOrNull(viewportY);
  if (vx === null || vy === null) return null;
  const metrics = await readPageMetrics(tab.id, deadlineMs);
  const bounds = await windowBoundsOf(tab.windowId);
  if (!metrics && !bounds) return null;
  // Chrome reports window bounds as the outer window, which is also what the
  // page's own window.screenX/screenY describe for a normal (non-maximized)
  // window. The viewport origin inside that frame is the non-client width and
  // the browser chrome (toolbar/tabstrip) height: outer - inner.
  const chromeX = metrics ? Math.max(0, Math.round(((metrics.outerWidth || 0) - (metrics.innerWidth || 0)) / 2)) : 0;
  const chromeY = metrics ? Math.max(0, (metrics.outerHeight || 0) - (metrics.innerHeight || 0)) : 0;
  let originX = null;
  let originY = null;
  if (metrics) {
    originX = metrics.screenX + chromeX;
    originY = metrics.screenY + chromeY;
    // Prefer the window's reported left/top when it agrees with the page
    // metrics (maximized / snapped windows report fractional or negative
    // values, so the window manager stays the reference when present).
    if (bounds && bounds.left !== null && bounds.top !== null) {
      const pageLeft = Math.round(metrics.screenX);
      const pageTop = Math.round(metrics.screenY);
      if (Math.abs(pageLeft - bounds.left) <= 24) originX = bounds.left + chromeX;
      if (Math.abs(pageTop - bounds.top) <= 24) originY = bounds.top + chromeY;
    }
  } else if (bounds && bounds.left !== null && bounds.top !== null) {
    originX = bounds.left;
    originY = bounds.top;
  }
  const screenX = clampPoint(originX + vx);
  const screenY = clampPoint(originY + vy);
  if (screenX === null || screenY === null) return null;
  return {
    screen_x: screenX,
    screen_y: screenY,
    // The point is derived from page metrics + reported window bounds, so it
    // is an approximation (DPI scaling, browser chrome height, page zoom).
    // The daemon's cursor cue must treat it as such.
    screen_point_approx: true,
  };
}

// Adds bounded screen coordinates to a pointer-call result, best effort.
async function withScreenPoint(tab, result, viewportX, viewportY, deadlineMs) {
  try {
    const point = await screenPointForTab(tab, viewportX, viewportY, deadlineMs);
    if (point) return Object.assign({}, result, point);
  } catch (_e) {
    // never fail an already-executed pointer action for a cue coordinate
  }
  return result;
}

function windowSummary(win, tabs, ownIds) {
  const list = Array.isArray(tabs) ? tabs : [];
  const owned = list.filter(function (t) { return ownIds.has(t.id); }).length;
  return {
    id: win.id,
    type: win.type || 'normal',
    focused: !!win.focused,
    incognito: !!win.incognito,
    state: win.state || 'normal',
    left: roundOrNull(win.left),
    top: roundOrNull(win.top),
    width: roundOrNull(win.width),
    height: roundOrNull(win.height),
    tab_count: list.length,
    gerald_tab_count: owned,
    foreign_tab_count: Math.max(0, list.length - owned),
    gerald_window: false,
  };
}

// ---------------------------------------------------------------------------
// Gerald window tracking
//
// `geraldWindowId` names the one normal browser window Gerald isolates its own
// tabs into. It is validated live against chrome.windows on every use: after a
// service-worker restart (or a user closing/mixing the window) a stale id is
// cleared instead of trusted. Ownership stays authoritative through ownTabs:
// anything not registered as Gerald-owned is foreign and is never moved.
// ---------------------------------------------------------------------------

function isNormalWindow(win) {
  return !!win && (win.type === undefined || win.type === 'normal');
}

async function liveWindow(windowId) {
  const id = numOrNull(windowId);
  if (id === null || id < 0) return null;
  try {
    const win = await chrome.windows.get(id);
    return isNormalWindow(win) ? win : null;
  } catch (_e) {
    return null;
  }
}

// Returns the validated Gerald window id, clearing stale state, or null.
async function ensureGeraldWindowId() {
  const state = await getState();
  const id = numOrNull(state.geraldWindowId);
  if (id === null || id < 0) return null;
  const win = await liveWindow(id);
  if (win) return win.id;
  await setState({ geraldWindowId: null });
  return null;
}

// Drop the Gerald window id when the user closes that window.
chrome.windows.onRemoved.addListener(function (windowId) {
  getState()
    .then(function (state) {
      if (numOrNull(state.geraldWindowId) === windowId) {
        return setState({ geraldWindowId: null });
      }
      return null;
    })
    .catch(function () {});
});

// Remember a Gerald window that was just (re)adopted.
async function rememberGeraldWindow(windowId) {
  const id = numOrNull(windowId);
  if (id === null || id < 0) return;
  await setState({ geraldWindowId: id });
}

// A Gerald window is a normal browser window that (a) holds at least one
// Gerald-owned tab and (b) holds no foreign tabs yet. That keeps "Gerald's
// window" and "the user's window" disjoint, which is exactly what
// workspace_arrange relies on.
async function geraldWindowCandidates(ownTabs) {
  const seen = new Set();
  const out = [];
  for (const tab of ownTabs) {
    if (seen.has(tab.windowId)) continue;
    seen.add(tab.windowId);
    const win = await liveWindow(tab.windowId);
    if (!win) continue;
    let tabs = [];
    try {
      tabs = await chrome.tabs.query({ windowId: win.id });
    } catch (_e) {
      tabs = [];
    }
    const ownIds = new Set(ownTabs.map(function (t) { return t.id; }));
    const foreign = tabs.filter(function (t) { return !ownIds.has(t.id); });
    out.push({ window: win, tabs: tabs, foreign: foreign });
  }
  return out;
}

// Ensure the dedicated Gerald window exists and report it plus whether this
// call created it. `ensureGeraldWindow({ create:false })` only reuses.
async function ensureGeraldWindow(params) {
  const options = params && typeof params === 'object' ? params : {};
  const mayCreate = options.create !== false;
  const state = await getState();
  const ownTabs = await getOwnTabs();

  const trackedId = numOrNull(state.geraldWindowId);
  if (trackedId !== null) {
    const win = await liveWindow(trackedId);
    if (win) {
      try {
        const tabs = await chrome.tabs.query({ windowId: win.id });
        return { window: win, created: false, reused: true, tabs: tabs };
      } catch (_e) {
        // fall through to candidates
      }
    } else if (numOrNull(state.geraldWindowId) !== null) {
      await setState({ geraldWindowId: null });
    }
  }

  const candidates = await geraldWindowCandidates(ownTabs);
  const pure = candidates.filter(function (c) { return c.foreign.length === 0; });
  if (pure.length > 0) {
    // Prefer the window already holding the most Gerald tabs.
    pure.sort(function (a, b) { return b.tabs.length - a.tabs.length; });
    const chosen = pure[0].window;
    await rememberGeraldWindow(chosen.id);
    return { window: chosen, created: false, reused: true, tabs: pure[0].tabs };
  }

  if (!mayCreate) {
    return { window: null, created: false, reused: false, tabs: [] };
  }

  // Create a fresh normal window, then give it a Gerald-owned tab so the
  // window is unambiguously Gerald's.
  let created;
  try {
    created = await chrome.windows.create({
      url: options.url || 'about:blank',
      type: 'normal',
      focused: options.focused === true,
    });
  } catch (err) {
    const msg = String(err && err.message ? err.message : err);
    throw makeError('window_create_failed', 'could not create the Gerald window: ' + msg, {
      sent: false,
      may_have_run: false,
    });
  }
  if (!created || typeof created.id !== 'number') {
    throw makeError('window_create_failed', 'browser window was not reported', {
      sent: true,
      may_have_run: true,
    });
  }
  const tab = await tabFromCreatedWindow(created);
  if (tab) await registerOwnTab(tab);
  await rememberGeraldWindow(created.id);
  const win = (await liveWindow(created.id)) || created;
  let tabs = [];
  try {
    tabs = await chrome.tabs.query({ windowId: created.id });
  } catch (_e) {
    tabs = [];
  }
  return { window: win, created: true, reused: false, tabs: tabs };
}

// ---------------------------------------------------------------------------
// Silent mode (the extension half of the daemon's `silent: true`)
//
// Silent mode means: Gerald's browsing must never steal the user's focus or
// put tabs in front of them. The daemon resolves the effective setting and
// sends `params.silent: true` on every tab/window-creating command; anything
// else (absent or false) behaves EXACTLY as before this code existed.
//
// Two mechanisms:
//   1. One dedicated SILENT window (`geraldSilentWindowId` in
//      chrome.storage.session, validated live and self-healed when closed) that
//      is created `state: 'minimized'` and never focused, plus `active: false`
//      tabs. Every agent tab lands there, so the user's own windows never
//      change at all.
//   2. A bounded activation scheduler (`withActiveTab`) for the very few
//      operations that genuinely need an ACTIVE tab. It remembers the previous
//      active tab and the window's minimized state, runs the operation, then
//      restores both. If the restore fails the caller gets
//      `silent_unsupported` instead of a silently visible window.
//
// Operations that cannot be made silent at all (focus/arrange/layout) answer
// `{ ok: false, error: { code: 'silent_unsupported', sent: false } }` before
// touching anything.
// ---------------------------------------------------------------------------

function wantSilent(params) {
  return !!(params && params.silent === true);
}

// Honest pre-dispatch refusal: nothing was touched, so `sent: false`.
function silentUnsupported(message, extra) {
  return makeError(
    'silent_unsupported',
    message || 'this operation needs a visible browser window; silent mode cannot do it',
    Object.assign({ sent: false, reason: 'silent_unsupported' }, extra || {}),
  );
}

async function readSilentWindowId() {
  const stored = await chrome.storage.session.get(['geraldSilentWindowId']);
  return numOrNull(stored.geraldSilentWindowId);
}

async function rememberSilentWindow(windowId) {
  const id = numOrNull(windowId);
  if (id === null || id < 0) return;
  await chrome.storage.session.set({ geraldSilentWindowId: id });
  await setState({ silentWindowId: id });
}

async function clearSilentWindow() {
  try {
    await chrome.storage.session.remove('geraldSilentWindowId');
  } catch (_e) {
    // nothing to clear
  }
  await setState({ silentWindowId: null });
}

// The stored silent window, or null. NEVER creates one and never mutates a
// window: safe for read-only reporting (status/list_windows/popup).
async function peekSilentWindow() {
  const id = await readSilentWindowId();
  if (id === null || id < 0) return null;
  const win = await liveWindow(id);
  if (!win) {
    await clearSilentWindow();
    return null;
  }
  return win;
}

// Get-or-create the silent window. A window the user restored is still reused
// (tabs are created `active: false`, so nothing steals focus) and is never
// focused, restored or repositioned by us.
async function getSilentWindow() {
  const existing = await peekSilentWindow();
  if (existing) return existing;
  let created;
  try {
    created = await chrome.windows.create({
      type: 'normal',
      state: 'minimized',
      focused: false,
      url: 'about:blank',
    });
  } catch (err) {
    const msg = String(err && err.message ? err.message : err);
    throw makeError('silent_window_failed', 'could not create the silent window: ' + msg, {
      sent: false,
    });
  }
  if (!created || typeof created.id !== 'number') {
    throw makeError('silent_window_failed', 'the browser did not report the silent window', {
      sent: true,
      may_have_run: true,
    });
  }
  await rememberSilentWindow(created.id);
  return (await liveWindow(created.id)) || created;
}

// The tab silent mode should act on when the caller supplied no tab_id: a tab
// of the silent window, never the user's active tab.
async function silentFallbackTab() {
  const win = await peekSilentWindow();
  if (!win) return null;
  try {
    const tabs = await chrome.tabs.query({ windowId: win.id });
    if (tabs.length === 0) return null;
    return tabs.find(function (t) { return t.active; }) || tabs[0];
  } catch (_e) {
    return null;
  }
}

// Bounded activation scheduler. `fn` runs while `tabId` is the active tab; the
// previously active tab and the window's minimized state are restored
// afterwards, whatever happens inside `fn`. A window that cannot be put back
// is reported as `silent_unsupported` rather than left visible.
async function withActiveTab(tabId, fn) {
  let tab;
  try {
    tab = await chrome.tabs.get(tabId);
  } catch (_e) {
    throw makeError('tab_not_found', 'tab ' + tabId + ' does not exist', { sent: false });
  }
  let win = null;
  try {
    win = await chrome.windows.get(tab.windowId);
  } catch (_e) {
    win = null;
  }
  const wasMinimized = !!(win && win.state === 'minimized');
  let previousTabId = null;
  try {
    const actives = await chrome.tabs.query({ windowId: tab.windowId, active: true });
    if (actives.length > 0 && actives[0].id !== tabId) previousTabId = actives[0].id;
  } catch (_e) {
    previousTabId = null;
  }
  if (wasMinimized) await chrome.windows.update(tab.windowId, { state: 'normal' });
  if (!tab.active) await chrome.tabs.update(tabId, { active: true });

  let result = null;
  let failure = null;
  try {
    result = await fn();
  } catch (err) {
    failure = err;
  }

  let restoreError = null;
  try {
    if (previousTabId !== null) await chrome.tabs.update(previousTabId, { active: true });
    if (wasMinimized) await chrome.windows.update(tab.windowId, { state: 'minimized' });
  } catch (err) {
    restoreError = err;
  }
  if (restoreError) {
    throw silentUnsupported(
      'the silent window could not be restored to its minimized state after the operation',
      { sent: true, may_have_run: true },
    );
  }
  if (failure) throw failure;
  return result;
}

// Drop the silent window id when the user closes that window.
chrome.windows.onRemoved.addListener(function (windowId) {
  readSilentWindowId()
    .then(function (id) {
      if (id !== null && id === windowId) return clearSilentWindow();
      return null;
    })
    .catch(function () {});
});

// ---------------------------------------------------------------------------
// Bounds / state normalization for chrome.windows.update / create
// ---------------------------------------------------------------------------

// `minimized`, `maximized` and `fullscreen` may never be combined with
// left/top/width/height in chrome.windows.update: normalize to one or the
// other, bounds winning when the caller sent them.
function normalizeWindowUpdate(params) {
  const p = params && typeof params === 'object' ? params : {};
  const update = {};
  const bounds = {};
  for (const key of ['left', 'top', 'width', 'height']) {
    const n = numOrNull(p[key]);
    if (n === null) continue;
    if (key === 'width' || key === 'height') {
      bounds[key] = clampInt(n, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, MIN_WINDOW_SIZE);
    } else {
      bounds[key] = clampInt(n, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0);
    }
  }
  const hasBounds = Object.keys(bounds).length > 0;

  let state = null;
  const rawState = p.state === undefined || p.state === null ? '' : String(p.state).trim().toLowerCase();
  if (rawState) {
    if (rawState === 'minimized' || rawState === 'minimize') state = 'minimized';
    else if (rawState === 'maximized' || rawState === 'maximize') state = 'maximized';
    else if (rawState === 'fullscreen' || rawState === 'full_screen') state = 'fullscreen';
    else if (rawState === 'normal' || rawState === 'restore' || rawState === 'restored') state = 'normal';
    else {
      throw makeError('invalid_state', 'state must be normal, minimized, maximized or fullscreen', {
        sent: false,
      });
    }
  }
  if (p.focused !== undefined && p.focused !== null) update.focused = p.focused === true;

  if (hasBounds) {
    Object.assign(update, bounds);
    if (state === null) {
      // Adding bounds to a minimized/maximized window needs a normal state
      // first, otherwise Chrome ignores the bounds.
      update.state = 'normal';
    } else if (state === 'normal') {
      update.state = 'normal';
    } else {
      throw makeError(
        'conflicting_window_state',
        'state ' + state + ' cannot be combined with bounds',
        { sent: false },
      );
    }
  } else if (state !== null) {
    update.state = state;
  }
  if (Object.keys(update).length === 0) {
    throw makeError('empty_update', 'no window_update parameter was supplied', { sent: false });
  }
  return update;
}

function normalizeWindowBounds(params) {
  const p = params && typeof params === 'object' ? params : {};
  const bounds = {};
  for (const key of ['left', 'top', 'width', 'height']) {
    const n = numOrNull(p[key]);
    if (n === null) continue;
    if (key === 'width' || key === 'height') {
      bounds[key] = clampInt(n, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, MIN_WINDOW_SIZE);
    } else {
      bounds[key] = clampInt(n, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0);
    }
  }
  return bounds;
}

// Split a work-area rectangle into two halves at `ratio` (left share).
// Accepts explicit numeric work bounds from the daemon; falls back to the
// work area of the window Chrome reports.
async function resolveWorkArea(params) {
  const p = params && typeof params === 'object' ? params : {};
  const hasWork =
    numOrNull(p.work_left) !== null &&
    numOrNull(p.work_top) !== null &&
    numOrNull(p.work_width) !== null &&
    numOrNull(p.work_height) !== null;
  if (hasWork) {
    const width = clampInt(p.work_width, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, 1280);
    const height = clampInt(p.work_height, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, 800);
    return {
      left: clampInt(p.work_left, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0),
      top: clampInt(p.work_top, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0),
      width: width,
      height: height,
      source: 'args',
    };
  }
  // Best effort: ask Chrome for the focused window's work area. A normal
  // window's `left/top/width/height` is the best numeric rectangle available
  // without the system.display permission (which we deliberately do not add).
  let reference = null;
  try {
    const focused = await chrome.windows.getLastFocused({ windowTypes: ['normal'] });
    if (focused && numOrNull(focused.left) !== null && numOrNull(focused.top) !== null) {
      reference = focused;
    }
  } catch (_e) {
    reference = null;
  }
  if (!reference) {
    try {
      const all = await chrome.windows.getAll({ windowTypes: ['normal'] });
      reference = (all || []).find(function (w) {
        return w && numOrNull(w.left) !== null && numOrNull(w.top) !== null;
      }) || null;
    } catch (_e) {
      reference = null;
    }
  }
  if (!reference) return null;
  const width = clampInt(reference.width, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, 1280);
  const height = clampInt(reference.height, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, 800);
  return {
    left: clampInt(reference.left, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0),
    top: clampInt(reference.top, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0),
    width: width,
    height: height,
    source: 'window_bounds',
  };
}

function splitRects(workArea, ratio) {
  const r = Math.max(0.25, Math.min(0.75, numOrNull(ratio) === null ? 0.5 : Number(ratio)));
  const leftWidth = Math.max(MIN_WINDOW_SIZE, Math.round(workArea.width * r));
  const rightWidth = Math.max(MIN_WINDOW_SIZE, workArea.width - leftWidth);
  return {
    ratio: r,
    left: {
      left: workArea.left,
      top: workArea.top,
      width: leftWidth,
      height: workArea.height,
    },
    right: {
      left: workArea.left + leftWidth,
      top: workArea.top,
      width: rightWidth,
      height: workArea.height,
    },
  };
}

// Reject any url that is not a plain http(s) page, so window creation can
// never be pointed at a javascript:/file:/chrome: URL.
function normalWindowUrl(rawUrl) {
  const candidate = String(rawUrl === undefined || rawUrl === null ? '' : rawUrl).trim();
  if (!candidate) return '';
  let parsed = null;
  try {
    parsed = new URL(candidate);
  } catch (_e) {
    throw makeError('invalid_url', 'url could not be parsed', { sent: false });
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw makeError('blocked_url_scheme', 'only http(s) urls are allowed', { sent: false });
  }
  if (!parsed.hostname) {
    throw makeError('invalid_url', 'url must include a host', { sent: false });
  }
  if (parsed.username || parsed.password) {
    throw makeError('invalid_url', 'urls with embedded credentials are not allowed', { sent: false });
  }
  return parsed.href;
}

// ---------------------------------------------------------------------------
// Page reads through chrome.scripting (static functions, isolated world).
// Never reads cookie/localStorage/password values; never returns form values.
// ---------------------------------------------------------------------------

async function runInPage(tabId, func, args, deadlineMs) {
  const budget = clampInt(deadlineMs, 500, 30000, 8000);
  let injection;
  try {
    injection = await withTimeout(
      chrome.scripting.executeScript({
        target: { tabId: tabId },
        world: 'ISOLATED',
        func: func,
        args: args || [],
      }),
      budget,
      'page_script_timeout',
      { sent: false, may_have_run: false },
    );
  } catch (err) {
    if (err && err.code) throw err;
    const msg = String(err && err.message ? err.message : err);
    throw makeError('page_unscriptable', 'cannot read this page: ' + msg, { sent: false });
  }
  return injection && injection[0] ? injection[0].result : undefined;
}

// -- injected functions: self-contained, no outer-scope references ----------

function pageTextFn() {
  const body = document.body;
  if (!body) return '';
  const clone = body.cloneNode(true);
  const junk = clone.querySelectorAll('script,style,noscript,template,svg,canvas');
  for (let i = 0; i < junk.length; i += 1) junk[i].remove();
  const raw = clone.innerText || clone.textContent || '';
  return raw.replace(/[ \t]+/g, ' ').replace(/\n{3,}/g, '\n\n').trim();
}

function pageHtmlFn(selector) {
  if (!selector) {
    return document.documentElement ? document.documentElement.outerHTML : '';
  }
  let el = null;
  try {
    el = document.querySelector(selector);
  } catch (_e) {
    return { __error: 'invalid_selector' };
  }
  if (!el) return null;
  return el.outerHTML;
}

function pageSnapshotFn(maxNodes) {
  const out = [];
  const SKIP = ['script', 'style', 'noscript', 'template', 'svg', 'canvas'];
  function textOf(el) {
    const t = String(el.innerText || el.textContent || '').replace(/\s+/g, ' ').trim();
    return t.length > 120 ? t.slice(0, 120) + '\u2026' : t;
  }
  function walk(node) {
    if (!node || out.length >= maxNodes || node.nodeType !== 1) return;
    const tag = String(node.tagName || '').toLowerCase();
    if (SKIP.indexOf(tag) !== -1) return;
    const role = node.getAttribute('role') || '';
    const label = node.getAttribute('aria-label') || '';
    const clickable = node.matches(
      'a,button,input,select,textarea,[role=button],[role=link],[onclick]',
    );
    const visible = !!(node.offsetWidth || node.offsetHeight || node.getClientRects().length);
    const type = tag === 'input' ? String(node.getAttribute('type') || '') : '';
    const sensitive = tag === 'input' && /password|hidden/i.test(type);
    if (visible && !sensitive && (clickable || role || label)) {
      out.push({
        ref: out.length,
        tag: tag,
        role: role || undefined,
        name: label || textOf(node) || undefined,
        type: type || undefined,
        href: tag === 'a' ? String(node.getAttribute('href') || '').slice(0, 200) : undefined,
      });
    }
    for (let i = 0; i < node.children.length; i += 1) walk(node.children[i]);
  }
  walk(document.body || document.documentElement);
  return out;
}

function findElementsFn(query, by, max) {
  const q = String(query || '').toLowerCase();
  const out = [];
  const all = document.querySelectorAll('a,button,input,select,textarea,[role],[aria-label]');
  for (let i = 0; i < all.length; i += 1) {
    if (out.length >= max) break;
    const el = all[i];
    const tag = String(el.tagName || '').toLowerCase();
    const type = tag === 'input' ? String(el.getAttribute('type') || '') : '';
    if (tag === 'input' && /password|hidden/i.test(type)) continue;
    // Deliberately never read el.value: it can hold typed secrets.
    const label = String(
      el.getAttribute('aria-label') ||
        el.getAttribute('placeholder') ||
        el.innerText ||
        el.getAttribute('name') ||
        '',
    )
      .replace(/\s+/g, ' ')
      .trim()
      .toLowerCase();
    const role = String(el.getAttribute('role') || el.tagName || '').toLowerCase();
    let match = false;
    if (by === 'css') {
      try {
        match = el.matches(query);
      } catch (_e) {
        match = false;
      }
    } else if (by === 'role') {
      match = role.indexOf(q) !== -1;
    } else {
      match = label.indexOf(q) !== -1;
    }
    if (!match) continue;
    const r = el.getBoundingClientRect();
    out.push({
      tag: tag,
      role: el.getAttribute('role') || undefined,
      text: label.slice(0, 120) || undefined,
      x: Math.round(r.x + r.width / 2),
      y: Math.round(r.y + r.height / 2),
      width: Math.round(r.width),
      height: Math.round(r.height),
    });
  }
  return out;
}

function elementExistsFn(selector) {
  try {
    return !!document.querySelector(selector);
  } catch (_e) {
    return false;
  }
}

function pageContainsTextFn(text) {
  if (!document.body) return false;
  return String(document.body.innerText || '').indexOf(text) !== -1;
}

// Scroll a target into view and report its viewport-center rect.
// mode is 'selector' or 'text'.
function targetRectFn(mode, value) {
  let el = null;
  if (mode === 'selector') {
    try {
      el = document.querySelector(value);
    } catch (_e) {
      return { __error: 'invalid_selector' };
    }
  } else {
    const candidates = document.querySelectorAll('a,button,[role=button],input,textarea');
    for (let i = 0; i < candidates.length; i += 1) {
      const c = candidates[i];
      const label = String(c.getAttribute('aria-label') || c.innerText || '');
      if (label.indexOf(value) !== -1) {
        el = c;
        break;
      }
    }
  }
  if (!el) return null;
  if (typeof el.scrollIntoView === 'function') el.scrollIntoView({ block: 'center' });
  else if (typeof el.focus === 'function') el.focus();
  const r = el.getBoundingClientRect();
  return { x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2) };
}

// ---------------------------------------------------------------------------
// Banner-free input: DOM actions injected with chrome.scripting
//
// These run in the page's ISOLATED world (no debugger attach, no "started
// debugging this browser" infobar). Synthetic events have isTrusted === false,
// so a site that requires trusted input will ignore them: every call therefore
// returns `method`, `resolved_by`, `occluded`, `post_check` and
// `possibly_ignored` + a `note` naming the trusted:true escape hatch. The
// trusted path keeps the old CDP Input.dispatch* implementation.
// ---------------------------------------------------------------------------

// Shared helpers are duplicated in each injected function because a
// chrome.scripting-injected function must be self-contained (no closures).
function domClickFn(req) {
  var CLICKABLE =
    'a[href],button,input,select,textarea,label,summary,[role="button"],[role="link"],' +
    '[role="checkbox"],[role="radio"],[role="tab"],[role="menuitem"],[role="switch"],' +
    '[onclick],[tabindex]';
  function describe(el) {
    if (!el) return null;
    var tag = String(el.tagName || '').toLowerCase();
    var id = el.id ? '#' + String(el.id).slice(0, 40) : '';
    return tag + id;
  }
  function labelOf(el) {
    if (!el) return '';
    var text = String(el.getAttribute('aria-label') || el.getAttribute('title') ||
      el.getAttribute('alt') || '');
    if (!text) {
      var tag = String(el.tagName || '').toLowerCase();
      if (tag === 'input' || tag === 'textarea' || tag === 'select') {
        var ph = String(el.getAttribute('placeholder') || el.getAttribute('name') || '');
        text = ph;
      } else {
        text = String(el.innerText || el.textContent || '');
      }
    }
    text = text.replace(/\s+/g, ' ').trim();
    return text.length > 60 ? text.slice(0, 60) + '\u2026' : text;
  }
  function snapshotState(el) {
    return {
      href: String(location.href || ''),
      scrollX: Math.round(window.scrollX || 0),
      scrollY: Math.round(window.scrollY || 0),
      active: describe(document.activeElement),
      checked: !!(el && ('checked' in el) ? el.checked : false),
      expanded: el ? String(el.getAttribute('aria-expanded') || '') : '',
      pressed: el ? String(el.getAttribute('aria-pressed') || '') : '',
    };
  }

  var target = null;
  var resolvedFrom = 'elementFromPoint';
  if (req.selector) {
    try {
      target = document.querySelector(String(req.selector));
    } catch (_e) {
      return { ok: false, reason: 'invalid_selector' };
    }
    resolvedFrom = 'selector';
  } else if (Number.isFinite(Number(req.x)) && Number.isFinite(Number(req.y))) {
    var hit = null;
    try {
      hit = document.elementFromPoint(Number(req.x), Number(req.y));
    } catch (_e) {
      hit = null;
    }
    if (!hit) return { ok: false, reason: 'no_element_at_point' };
    target = hit;
    // Bounded ancestor refinement: elementFromPoint often lands on a span/img
    // inside the real control.
    for (var up = 0; up < 6 && target; up += 1) {
      if (target.matches && target.matches(CLICKABLE)) break;
      target = target.parentElement;
    }
    if (!target) target = hit;
    resolvedFrom = target === hit ? 'elementFromPoint' : 'ancestor';
  } else if (req.text) {
    var wanted = String(req.text);
    var candidates = document.querySelectorAll(CLICKABLE);
    for (var i = 0; i < candidates.length && i < 1500; i += 1) {
      var c = candidates[i];
      if (labelOf(c).indexOf(wanted) !== -1) { target = c; break; }
    }
    resolvedFrom = 'text';
  } else {
    return { ok: false, reason: 'invalid_target' };
  }
  if (!target) return { ok: false, reason: 'not_found', resolved_from: resolvedFrom };

  var tag = String(target.tagName || '').toLowerCase();
  var type = tag === 'input' ? String(target.getAttribute('type') || 'text').toLowerCase() : '';
  if (tag === 'input' && type === 'file') {
    return { ok: false, reason: 'file_input_requires_upload_api' };
  }
  if (target.disabled === true || target.getAttribute('aria-disabled') === 'true') {
    return { ok: false, reason: 'disabled', resolved_from: resolvedFrom };
  }

  var scrolled = false;
  var r = target.getBoundingClientRect();
  if ((r.top < 0 || r.left < 0 || r.bottom > window.innerHeight || r.right > window.innerWidth) &&
      typeof target.scrollIntoView === 'function') {
    try {
      target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      scrolled = true;
    } catch (_e2) {
      try { target.scrollIntoView(); scrolled = true; } catch (_e3) { /* ignore */ }
    }
  }
  r = target.getBoundingClientRect();
  if (!(r.width > 0 && r.height > 0)) {
    return { ok: false, reason: 'not_visible', resolved_from: resolvedFrom };
  }
  var style = null;
  try { style = window.getComputedStyle(target); } catch (_e4) { style = null; }
  if (style && (style.display === 'none' || style.visibility === 'hidden')) {
    return { ok: false, reason: 'not_visible', resolved_from: resolvedFrom };
  }

  var cx = Math.round(r.x + r.width / 2);
  var cy = Math.round(r.y + r.height / 2);
  var occludedBy = null;
  try {
    var top = document.elementFromPoint(cx, cy);
    if (top && top !== target && !target.contains(top) && !top.contains(target)) {
      occludedBy = describe(top);
    }
  } catch (_e5) { /* ignore */ }

  var before = snapshotState(target);
  try {
    if (typeof target.focus === 'function') target.focus({ preventScroll: true });
    if (typeof target.click === 'function') target.click();
    else {
      target.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
    }
  } catch (err) {
    return { ok: false, reason: 'click_failed', message: String(err && err.message ? err.message : err) };
  }
  var after = snapshotState(target);
  var post = {
    url_changed: before.href !== after.href,
    focus_changed: before.active !== after.active,
    state_changed: before.checked !== after.checked || before.expanded !== after.expanded ||
      before.pressed !== after.pressed,
    scroll_changed: before.scrollX !== after.scrollX || before.scrollY !== after.scrollY,
  };
  var anyEffect = post.url_changed || post.focus_changed || post.state_changed || post.scroll_changed;
  return {
    ok: true,
    tag: tag,
    id: target.id ? String(target.id).slice(0, 60) : '',
    text: labelOf(target),
    resolved_from: resolvedFrom,
    scrolled: scrolled,
    occluded: !!occludedBy,
    occluded_by: occludedBy,
    point: { x: cx, y: cy },
    post_check: post,
    any_effect: anyEffect,
  };
}

function domTypeFn(req) {
  var target = null;
  if (req.selector) {
    try { target = document.querySelector(String(req.selector)); } catch (_e) {
      return { ok: false, reason: 'invalid_selector' };
    }
  }
  if (!target) {
    var active = document.activeElement;
    if (active && active !== document.body && active !== document.documentElement) target = active;
  }
  if (!target) return { ok: false, reason: 'target_not_found' };

  var tag = String(target.tagName || '').toLowerCase();
  var text = String(req.text === undefined || req.text === null ? '' : req.text);
  var scrolled = false;
  var r = target.getBoundingClientRect();
  if ((r.top < 0 || r.left < 0 || r.bottom > window.innerHeight || r.right > window.innerWidth) &&
      typeof target.scrollIntoView === 'function') {
    try {
      target.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
      scrolled = true;
    } catch (_e2) { /* ignore */ }
  }
  if (typeof target.focus === 'function') target.focus({ preventScroll: true });

  var wrote = false;
  if (tag === 'input' || tag === 'textarea') {
    var proto = tag === 'input' ? window.HTMLInputElement.prototype : window.HTMLTextAreaElement.prototype;
    var desc = Object.getOwnPropertyDescriptor(proto, 'value');
    var nextValue = req.clear === true ? text : String(target.value === undefined ? '' : target.value) + text;
    try {
      if (desc && typeof desc.set === 'function') desc.set.call(target, nextValue);
      else target.value = nextValue;
      wrote = true;
    } catch (_e3) {
      try { target.value = nextValue; wrote = true; } catch (_e4) { wrote = false; }
    }
    try {
      target.dispatchEvent(new Event('input', { bubbles: true }));
      target.dispatchEvent(new Event('change', { bubbles: true }));
    } catch (_e5) { /* ignore */ }
  } else if (target.isContentEditable || target.getAttribute('contenteditable') === '' ||
             target.getAttribute('contenteditable') === 'true') {
    try {
      if (req.clear === true) {
        var range = document.createRange();
        range.selectNodeContents(target);
        var sel = window.getSelection();
        sel.removeAllRanges();
        sel.addRange(range);
      }
      wrote = document.execCommand('insertText', false, text);
      if (!wrote) {
        target.textContent = (req.clear === true ? '' : String(target.textContent || '')) + text;
        wrote = true;
      }
      target.dispatchEvent(new Event('input', { bubbles: true }));
    } catch (_e6) { wrote = false; }
  } else {
    return { ok: false, reason: 'not_editable', tag: tag };
  }

  var r2 = target.getBoundingClientRect();
  return {
    ok: wrote,
    reason: wrote ? undefined : 'write_failed',
    tag: tag,
    scrolled: scrolled,
    point: {
      x: Math.round(r2.x + r2.width / 2),
      y: Math.round(r2.y + r2.height / 2),
    },
  };
}

function domKeyFn(req) {
  var MODIFIER_KEYS = { Control: 1, Shift: 1, Alt: 1, Meta: 1 };
  var key = String(req.key || '');
  if (!key) return { ok: false, reason: 'invalid_key' };
  var mods = Array.isArray(req.modifiers) ? req.modifiers.map(function (m) {
    return String(m || '').toLowerCase();
  }) : [];
  var eventInit = {
    key: key,
    code: req.code ? String(req.code) : (key.length === 1 ? 'Key' + key.toUpperCase() : key),
    bubbles: true,
    cancelable: true,
    composed: true,
    ctrlKey: mods.indexOf('ctrl') !== -1,
    altKey: mods.indexOf('alt') !== -1,
    shiftKey: mods.indexOf('shift') !== -1,
    metaKey: mods.indexOf('meta') !== -1,
  };
  var target = document.activeElement;
  if (!target || target === document.body || target === document.documentElement) {
    target = document.body || document.documentElement;
  }
  var notPrevented = true;
  var submitAttempted = false;
  try {
    var down = new KeyboardEvent('keydown', eventInit);
    notPrevented = target.dispatchEvent(down);
    if (!MODIFIER_KEYS[key]) {
      target.dispatchEvent(new KeyboardEvent('keypress', eventInit));
    }
    target.dispatchEvent(new KeyboardEvent('keyup', eventInit));
  } catch (err) {
    return { ok: false, reason: 'key_failed', message: String(err && err.message ? err.message : err) };
  }
  var tag = String((target.tagName || '')).toLowerCase();
  var inFormField = tag === 'input' || tag === 'textarea' || tag === 'select';
  if (key === 'Enter' && inFormField && notPrevented && target.form &&
      typeof target.form.requestSubmit === 'function') {
    try {
      target.form.requestSubmit();
      submitAttempted = true;
    } catch (_e2) { submitAttempted = false; }
  }
  return {
    ok: true,
    target: tag + (target.id ? '#' + String(target.id).slice(0, 40) : ''),
    default_prevented: !notPrevented,
    submit_attempted: submitAttempted,
    note: 'synthetic key events do not trigger default browser behaviour ' +
      '(Tab focus movement, browser shortcuts); use trusted:true for those',
  };
}

function domScrollFn(req) {
  var before = { x: Math.round(window.scrollX || 0), y: Math.round(window.scrollY || 0) };
  if (req.selector) {
    var el = null;
    try { el = document.querySelector(String(req.selector)); } catch (_e) {
      return { ok: false, reason: 'invalid_selector' };
    }
    if (!el) return { ok: false, reason: 'target_not_found' };
    try {
      el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
    } catch (_e2) {
      try { el.scrollIntoView(); } catch (_e3) { return { ok: false, reason: 'scroll_failed' }; }
    }
    var r = el.getBoundingClientRect();
    return {
      ok: true,
      point: { x: Math.round(r.x + r.width / 2), y: Math.round(r.y + r.height / 2) },
      rect: { x: Math.round(r.x), y: Math.round(r.y), w: Math.round(r.width), h: Math.round(r.height) },
      moved: Math.round(window.scrollX || 0) !== before.x || Math.round(window.scrollY || 0) !== before.y,
    };
  }
  var dx = Number(req.dx) || 0;
  var dy = Number(req.dy) || 0;
  if (Number.isFinite(Number(req.x)) && Number.isFinite(Number(req.y))) {
    var hit = document.elementFromPoint(Number(req.x), Number(req.y));
    var scroller = hit;
    for (var i = 0; i < 6 && scroller; i += 1) {
      if (scroller.scrollHeight > scroller.clientHeight &&
          /(auto|scroll)/.test(String(getComputedStyle(scroller).overflowY || ''))) break;
      scroller = scroller.parentElement;
    }
    if (scroller && scroller !== document.documentElement && scroller !== document.body &&
        scroller.scrollHeight > scroller.clientHeight) {
      scroller.scrollTop += dy;
      scroller.scrollLeft += dx;
      return { ok: true, moved: true, scroll_target: 'element' };
    }
  }
  try {
    window.scrollBy({ left: dx, top: dy, behavior: 'instant' });
  } catch (_e4) {
    window.scrollBy(dx, dy);
  }
  var after = { x: Math.round(window.scrollX || 0), y: Math.round(window.scrollY || 0) };
  return {
    ok: true,
    moved: after.x !== before.x || after.y !== before.y,
    before: before,
    after: after,
  };
}

// Arbitrary page evaluation (opt-in only, CDP so the page CSP cannot block it).
async function evalWithCdp(tabId, expression, deadlineMs) {
  const res = await withCdp(tabId, function () {
    return cdpSend(
      tabId,
      'Runtime.evaluate',
      { expression: expression, returnByValue: true, awaitPromise: true },
      deadlineMs || 12000,
    );
  });
  if (res && res.exceptionDetails) {
    throw makeError('page_eval_error', String(res.exceptionDetails.text || 'evaluation failed'), {
      sent: true,
      may_have_run: true,
    });
  }
  return res && res.result ? res.result.value : undefined;
}

async function waitForTabComplete(tabId, timeoutMs) {
  const start = Date.now();
  while (Date.now() - start < timeoutMs) {
    try {
      const tab = await chrome.tabs.get(tabId);
      if (tab && tab.status === 'complete') return true;
    } catch (_e) {
      return false;
    }
    await sleep(200);
  }
  return false;
}

// ---------------------------------------------------------------------------
// Tab creation that survives "no current window"
//
// Gerald's managed Chrome launches with --no-startup-window, so the extension
// service worker can be paired while the profile still has zero normal browser
// windows. chrome.tabs.create() then rejects with "No current window" (the
// service worker's "current window" falls back to the last active window, and
// there may be none). In exactly that case we ask Chrome for a real window
// instead, so the first browser_open_tab/browser_search command creates the
// managed window on demand. Every other tabs.create failure is re-thrown
// unchanged, and nothing here touches the sent/may_have_run contract: the
// fallback only runs on a definite pre-command rejection.
// ---------------------------------------------------------------------------

function isNoCurrentWindowError(err) {
  if (!err) return false;
  const msg = String(err && err.message ? err.message : err);
  // Case-insensitive message match; the numeric WINDOW_ID_NONE (-1) surfaces
  // as "No current window" / "no current window" in Chromium's error text.
  return /no\s+current\s+window/i.test(msg) || /window\s+id\s+none/i.test(msg);
}

// The window we resolved just went away (user closed it between the resolve and
// the tabs.create call). Chromium says "No window with id: N."
function isWindowGoneError(err) {
  if (!err) return false;
  const msg = String(err && err.message ? err.message : err);
  return /no\s+window\s+with\s+id/i.test(msg) || /invalid\s+window\s+id/i.test(msg);
}

// Resolve the tab a freshly created window opened with. `win.tabs` is populated
// on most Chrome versions; otherwise query the window (bounded retries, since
// the tab can appear a beat after the window does).
async function tabFromCreatedWindow(win) {
  const fromEvent = win && Array.isArray(win.tabs) ? win.tabs : [];
  if (fromEvent.length > 0) {
    return fromEvent.find(function (t) { return t && t.active; }) || fromEvent[0];
  }
  const windowId = win && typeof win.id === 'number' ? win.id : -1;
  if (windowId < 0) return null;
  const deadline = Date.now() + 700;
  do {
    try {
      const active = await chrome.tabs.query({ windowId: windowId, active: true });
      if (active.length > 0) return active[0];
      const any = await chrome.tabs.query({ windowId: windowId });
      if (any.length > 0) return any[0];
    } catch (_e) {
      // window went away; stop polling
      return null;
    }
    await sleep(100);
  } while (Date.now() < deadline);
  return null;
}

// Resolve an existing NORMAL browser window to open a tab in, or null when the
// profile has none.
//
// Why this exists: in a service worker `chrome.tabs.create()` without an
// explicit windowId targets "the current window", which for a service worker
// falls back to the last ACTIVE window (and may be a non-normal one, or none at
// all). When the last active window is not normal (popup/devtools/app, or the
// overlay held focus) the call rejects with "No current window" even though the
// user has perfectly good normal windows open. Asking for a normal window
// explicitly (last focused first, then any) makes tabs land in the user's
// existing window instead of creating a new one.
async function resolveNormalWindowId() {
  try {
    const focused = await chrome.windows.getLastFocused({ windowTypes: ['normal'] });
    const id = focused ? numOrNull(focused.id) : null;
    if (id !== null && id >= 0) return Math.trunc(id);
  } catch (_e) {
    // no focused normal window (or the API refused): fall through
  }
  try {
    const all = await chrome.windows.getAll({ windowTypes: ['normal'] });
    const found = (all || []).find(function (w) {
      return w && numOrNull(w.id) !== null && Number(w.id) >= 0;
    });
    if (found) return Math.trunc(Number(found.id));
  } catch (_e) {
    // no normal window at all
  }
  return null;
}

// Bring the window a tab was just created in to the front. Best effort: a
// focus failure must never fail an otherwise successful tab creation.
async function focusWindowBestEffort(windowId) {
  const id = numOrNull(windowId);
  if (id === null || id < 0) return;
  try {
    await chrome.windows.update(Math.trunc(id), { focused: true });
  } catch (_e) {
    // focusing is cosmetic
  }
}

// `windowId` (optional) pins the tab to an explicit window - the silent window
// passes it so silent tabs never land in a user window. With a window id the
// "no current window" resolution below is skipped entirely.
async function createTabInAvailableWindow(url, active, windowId) {
  const pinned = numOrNull(windowId) !== null && Number(windowId) >= 0;
  const create = { url: url, active: active };
  if (pinned) {
    create.windowId = Math.trunc(Number(windowId));
    // Pinned: an explicit window that may legitimately be minimized/silent, so
    // never focus it and never fall back to creating a window.
    return await chrome.tabs.create(create);
  }

  // Unpinned: prefer an existing NORMAL window so the tab joins the window the
  // user already has, rather than relying on the service worker's "current
  // window" (which can be a popup/devtools window or none at all).
  const targetWindowId = await resolveNormalWindowId();
  if (targetWindowId !== null) {
    let tab = null;
    try {
      tab = await chrome.tabs.create(Object.assign({}, create, { windowId: targetWindowId }));
    } catch (err) {
      // A window error re-resolves below; anything else (bad url, quota, ...)
      // is re-thrown unchanged.
      if (!isNoCurrentWindowError(err) && !isWindowGoneError(err)) throw err;
    }
    if (!tab) {
      // The resolved window can vanish between resolving and creating (the user
      // closed it): re-resolve once before giving up on existing windows.
      const retryId = await resolveNormalWindowId();
      if (retryId !== null) {
        try {
          tab = await chrome.tabs.create(Object.assign({}, create, { windowId: retryId }));
        } catch (err) {
          if (!isNoCurrentWindowError(err) && !isWindowGoneError(err)) throw err;
        }
      }
    }
    if (tab) {
      // The user expects a Gerald-opened tab to come forward, so focus the
      // window it landed in when the caller asked for an active tab.
      if (active !== false) await focusWindowBestEffort(tab.windowId);
      return tab;
    }
  }

  // No normal window exists at all: the managed headless profile case. Ask
  // Chrome for a real window so the first open_tab/search creates it on demand.
  const win = await chrome.windows.create({ url: url, focused: active !== false });
  const tab = await tabFromCreatedWindow(win);
  if (!tab) {
    // The window was already created, so report honestly rather than pretend
    // the command never ran.
    throw makeError('tab_create_failed', 'browser window opened but its tab was not reported', {
      sent: true,
      may_have_run: true,
    });
  }
  return tab;
}

// ---------------------------------------------------------------------------
// Search helpers
//
// The search provider is `browser-default` by default: the daemon sends no
// `params.url`, so the extension calls chrome.search.query for the browser's
// configured provider and then reads the resulting tab. A concrete
// GERALD_BROWSER_SEARCH_URL template (or a daemon-supplied `url`) overrides
// that and wins. Chrome's chrome.search.query only opens the search page and
// never returns results itself.
// ---------------------------------------------------------------------------

// Returns the parsed URL when `raw` is a usable http(s) search URL, or null
// when nothing was supplied. A supplied-but-unusable URL is refused honestly
// before anything is dispatched (sent:false).
function resolveSearchUrl(raw) {
  if (raw === undefined || raw === null) return null;
  const candidate = String(raw).trim();
  if (!candidate) return null;
  let parsed = null;
  try {
    parsed = new URL(candidate);
  } catch (_e) {
    throw makeError('invalid_url', 'search url could not be parsed', { sent: false });
  }
  if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') {
    throw makeError('blocked_url_scheme', 'only http(s) search URLs are allowed', { sent: false });
  }
  if (!parsed.hostname) {
    throw makeError('invalid_url', 'search url must include a host', { sent: false });
  }
  if (parsed.username || parsed.password) {
    throw makeError('invalid_url', 'search urls with embedded credentials are not allowed', {
      sent: false,
    });
  }
  return parsed;
}

// Bare hostname of a URL, or '' when it cannot be parsed.
function hostnameOf(raw) {
  try {
    return new URL(String(raw || '')).hostname || '';
  } catch (_e) {
    return '';
  }
}

// Short, host-like engine label ("duckduckgo.com"); never carries the query.
function searchSiteLabel(site, hostname) {
  const raw = site !== undefined && site !== null && String(site).trim()
    ? String(site).trim()
    : String(hostname || '');
  return truncate(raw, 120).text;
}

// Read bounded page text from a search-result tab. Navigation already
// happened, so a failed read is reported as `text: null` plus a token-free
// error instead of pretending results were read.
async function readSearchText(tabId, maxChars, deadlineMs) {
  const max = clampInt(maxChars, 100, LIMITS.maxTextChars, LIMITS.maxTextChars);
  try {
    const text = await runInPage(tabId, pageTextFn, [], deadlineMs);
    const cut = truncate(text || '', max);
    return { text: cut.text, total_chars: cut.total_chars, truncated: cut.truncated };
  } catch (err) {
    const code = err && err.code ? String(err.code) : 'page_read_failed';
    // keep only the fixed prefix of the message: page errors can echo the URL
    const message = String(err && err.message ? err.message : code).slice(0, 120);
    return {
      text: null,
      total_chars: 0,
      truncated: false,
      text_error: { code: code, message: message },
      may_have_run: true,
    };
  }
}

// ---------------------------------------------------------------------------
// Method handlers (the canonical browser tool surface)
// ---------------------------------------------------------------------------

const handlers = {
  async status() {
    const state = await getState();
    const own = await getOwnTabs();
    const silentWin = await peekSilentWindow();
    return {
      connected: state.connection === 'connected',
      paused: state.paused,
      eval_enabled: state.evalEnabled,
      browser: /Edg\//.test(navigator.userAgent) ? 'edge' : 'chrome',
      open_tabs: own.length,
      extension_version: chrome.runtime.getManifest().version,
      // Silent browsing is daemon-driven per command; the extension reports
      // whether a silent window is currently alive so the caller can tell an
      // already-silent session from a fresh one.
      silent_window_id: silentWin ? silentWin.id : null,
      silent_window_state: silentWin ? (silentWin.state || null) : null,
      // Realtime observation: how many agent tabs currently have a live snapshot.
      observed_tabs: GeraldObserverHost.observedTabCount(),
      debugger_attached_tabs: cdpSessions.size,
    };
  },

  async list_tabs() {
    const all = await chrome.tabs.query({});
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    return {
      tabs: all.map(function (t) { return tabSummary(t, ownIds.has(t.id)); }),
    };
  },

  async get_active_tab() {
    const tab = await resolveTab({});
    const own = await getOwnTabs();
    return { tab: tabSummary(tab, own.some(function (t) { return t.id === tab.id; })) };
  },

  async get_page_text(params) {
    const tab = await resolveTab(params);
    const text = await runInPage(tab.id, pageTextFn, [], params.deadline_ms);
    const max = clampInt(params.max_chars, 100, LIMITS.maxTextChars, LIMITS.maxTextChars);
    const cut = truncate(text || '', max);
    return {
      tab_id: tab.id,
      url: redactUrl(tab.url),
      text: cut.text,
      truncated: cut.truncated,
      total_chars: cut.total_chars,
    };
  },

  async get_page_html(params) {
    const tab = await resolveTab(params);
    const selector = params.selector ? String(params.selector) : '';
    const html = await runInPage(tab.id, pageHtmlFn, [selector], params.deadline_ms);
    if (html && typeof html === 'object' && html.__error === 'invalid_selector') {
      throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
    }
    if (selector && (html === null || html === undefined)) {
      throw makeError('selector_not_found', 'no element matched selector', { sent: false });
    }
    const max = clampInt(params.max_chars, 100, LIMITS.maxHtmlChars, LIMITS.maxHtmlChars);
    const cut = truncate(html || '', max);
    return {
      tab_id: tab.id,
      url: redactUrl(tab.url),
      html: cut.text,
      truncated: cut.truncated,
      total_chars: cut.total_chars,
    };
  },

  async get_page_snapshot(params) {
    const tab = await resolveTab(params);
    const max = clampInt(params.max_nodes, 10, LIMITS.maxSnapshotNodes, LIMITS.maxSnapshotNodes);
    const nodes = await runInPage(tab.id, pageSnapshotFn, [max], params.deadline_ms);
    const list = Array.isArray(nodes) ? nodes : [];
    return { tab_id: tab.id, url: redactUrl(tab.url), nodes: list, truncated: list.length >= max };
  },

  async find_elements(params) {
    const tab = await resolveTab(params);
    const query = String(params.query || '');
    const by = String(params.by || 'text');
    const max = clampInt(params.max_results, 1, LIMITS.maxElements, LIMITS.maxElements);
    const elements = await runInPage(tab.id, findElementsFn, [query, by, max], params.deadline_ms);
    return { tab_id: tab.id, elements: Array.isArray(elements) ? elements : [] };
  },

  async screenshot(params) {
    const tab = await resolveTab(params);
    const silent = wantSilent(params);
    const format = String(params.format || 'png').toLowerCase() === 'jpeg' ? 'jpeg' : 'png';
    const capture = async function () {
      return withCdp(tab.id, function () {
        return cdpSend(
          tab.id,
          'Page.captureScreenshot',
          { format: format, captureBeyondViewport: false },
          params.deadline_ms || 15000,
        );
      });
    };

    // Banner-free path: chrome.tabs.captureVisibleTab needs no debugger at all.
    // It captures the ACTIVE tab of a window, so it is only usable when the
    // target tab is already active in a normal window (never in silent mode,
    // where the tab sits in the minimized silent window and activating it would
    // be exactly the focus theft silent mode prevents).
    let b64 = '';
    let method = '';
    let brieflyActivated = false;
    let res = null;
    const canUseVisibleTab = !silent && tab.active === true &&
      typeof chrome.tabs.captureVisibleTab === 'function';
    if (canUseVisibleTab) {
      try {
        const dataUrl = await withTimeout(
          chrome.tabs.captureVisibleTab(tab.windowId, { format: format }),
          5000,
          'screenshot_timeout',
          { sent: false },
        );
        const idx = typeof dataUrl === 'string' ? dataUrl.indexOf(',') : -1;
        if (idx > 0) {
          b64 = dataUrl.slice(idx + 1);
          method = 'capture_visible_tab';
        }
      } catch (_e) {
        // quota / occluded window / unsupported: fall through to CDP
        b64 = '';
      }
    }
    if (!b64 && silent) {
      // Silent: try the CDP capture WITHOUT activating anything first. CDP
      // Page.captureScreenshot renders the tab's own compositor, so a tab in a
      // minimized window normally still produces a frame. Only if that comes
      // back empty do we fall back to the bounded activation scheduler, which
      // briefly un-minimizes the silent window and always puts it back.
      try {
        res = await capture();
      } catch (_e) {
        res = null;
      }
      if (!res || !res.data) {
        brieflyActivated = true;
        res = await withActiveTab(tab.id, capture);
      }
      b64 = res && res.data ? res.data : '';
      method = 'cdp';
    } else if (!b64) {
      res = await capture();
      b64 = res && res.data ? res.data : '';
      method = 'cdp';
    }
    if (!b64) throw makeError('screenshot_failed', 'no image data returned', { sent: false });
    const approxBytes = Math.floor((b64.length * 3) / 4);
    if (approxBytes > LIMITS.maxScreenshotBytes) {
      throw makeError('screenshot_too_large', 'screenshot exceeds the configured size limit', {
        sent: false,
      });
    }
    const out = {
      tab_id: tab.id,
      url: redactUrl(tab.url),
      format: format,
      base64: b64,
      bytes: approxBytes,
      method: method,
      // The viewport only: captureVisibleTab cannot capture beyond the viewport.
      viewport_only: true,
    };
    if (method === 'cdp') {
      out.note = 'captured through the debugger (Chrome briefly showed its debugging infobar)';
    }
    if (silent) {
      out.silent = true;
      out.briefly_activated = brieflyActivated;
    }
    return out;
  },

  async read_console(params) {
    const max = clampInt(params.max_entries, 1, LIMITS.maxLogEntries, 50);
    // Console events can only be streamed over CDP (no history replay), so this
    // is one of the two documented banner-bearing features: the session is held
    // open for this tab until reset_session/browser_observe's tab closes.
    let banner = false;
    if (params.tab_id !== undefined && params.tab_id !== null) {
      const tabId = numOrNull(params.tab_id);
      if (tabId !== null) {
        try {
          await cdpHoldFeature(Math.trunc(tabId), 'console');
          banner = true;
        } catch (err) {
          // Report honestly but still return whatever was already buffered.
          return {
            entries: consoleBuffer.slice(-max),
            debugger_banner: false,
            warning: String(err && err.message ? err.message : err),
          };
        }
      }
    }
    const tabId = numOrNull(params.tab_id);
    const entries = tabId === null
      ? consoleBuffer.slice(-max)
      : consoleBuffer.filter(function (e) { return e.tabId === Math.trunc(tabId); }).slice(-max);
    return {
      entries: entries,
      debugger_banner: banner,
      note: banner
        ? 'console capture requires an attached debugger for this tab, so Chrome shows ' +
          'its debugging infobar until the tab navigates, closes, or control is paused'
        : 'no tab_id: returned the already-buffered entries only',
    };
  },

  async read_network(params) {
    const max = clampInt(params.max_entries, 1, LIMITS.maxLogEntries, 50);
    // Network events have no history replay either: attach BEFORE the requests
    // you care about. This is the other documented banner-bearing feature.
    let banner = false;
    const tabId = numOrNull(params.tab_id);
    if (tabId !== null) {
      try {
        await cdpHoldFeature(Math.trunc(tabId), 'network');
        banner = true;
      } catch (err) {
        return {
          entries: networkBuffer.slice(-max),
          debugger_banner: false,
          warning: String(err && err.message ? err.message : err),
        };
      }
    }
    const entries = tabId === null
      ? networkBuffer.slice(-max)
      : networkBuffer.filter(function (e) { return e.tabId === Math.trunc(tabId); }).slice(-max);
    return {
      entries: entries,
      debugger_banner: banner,
      note: banner
        ? 'network capture attaches a debugger for this tab (Chrome shows its debugging ' +
          'infobar) and only records requests made after the attach'
        : 'no tab_id: returned the already-buffered entries only',
    };
  },

  // Realtime observation (pull model): returns the bounded interactive-element
  // snapshot of an agent-owned tab. See observer_host.js.
  async observe(params) {
    const out = await GeraldObserverHost.observe(params || {});
    if (wantSilent(params) && out && typeof out === 'object') out.silent = true;
    return out;
  },

  async wait_for(params) {
    const tab = await resolveTab(params);
    const timeoutMs = clampInt(params.timeout_ms, 100, 30000, 5000);
    const selector = params.selector ? String(params.selector) : '';
    const text = params.text ? String(params.text) : '';
    if (!selector && !text) {
      throw makeError('invalid_target', 'selector or text is required', { sent: false });
    }
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      try {
        const ok = selector
          ? await runInPage(tab.id, elementExistsFn, [selector], 2000)
          : await runInPage(tab.id, pageContainsTextFn, [text], 2000);
        if (ok) return { found: true, waited_ms: Date.now() - start };
      } catch (_e) {
        // page still navigating; keep polling until the deadline
      }
      await sleep(250);
    }
    return { found: false, waited_ms: Date.now() - start };
  },

  async open_tab(params) {
    const url = String(params.url || 'about:blank');
    const silent = wantSilent(params);
    let tab;
    if (silent) {
      // Silent: the tab goes into the dedicated, never-focused silent window,
      // inactive, so the user's windows and focus are untouched.
      const win = await getSilentWindow();
      tab = await createTabInAvailableWindow(url, false, win.id);
    } else {
      tab = await createTabInAvailableWindow(url, params.active !== false);
    }
    await registerOwnTab(tab);
    if (params.wait_for_load !== false) {
      await waitForTabComplete(tab.id, clampInt(params.deadline_ms, 1000, 30000, 15000));
    }
    const fresh = await chrome.tabs.get(tab.id).catch(function () { return tab; });
    const out = { tab: tabSummary(fresh, true), sent: true };
    if (silent) out.silent = true;
    return out;
  },

  async navigate(params) {
    const tab = await resolveTab(params);
    const url = String(params.url || '');
    if (!url) throw makeError('invalid_url', 'url is required', { sent: false });
    if (!/^(https?|about):/i.test(url)) {
      throw makeError('blocked_url_scheme', 'only http(s) and about: URLs are allowed', {
        sent: false,
      });
    }
    await withTimeout(
      chrome.tabs.update(tab.id, { url: url }),
      5000,
      'navigation_sent_unknown',
      { sent: 'unknown', may_have_run: true },
    );
    await waitForTabComplete(tab.id, clampInt(params.deadline_ms, 1000, 30000, 15000));
    const fresh = await chrome.tabs.get(tab.id).catch(function () { return tab; });
    const out = { tab: tabSummary(fresh, false), sent: true };
    if (wantSilent(params)) out.silent = true;
    return out;
  },

  async search(params) {
    const query = String(params.query || '').trim();
    if (!query) throw makeError('empty_query', 'query is required', { sent: false });
    const engine = String(params.engine || 'default').toLowerCase();
    const newTab = params.new_tab !== false;
    const searchUrl = resolveSearchUrl(params.url);
    // One overall budget: the load wait and the page read both happen inside
    // the single command deadline the daemon allows for `search`, so the tab
    // is never left loading when the command times out.
    const budget = clampInt(params.deadline_ms, 3000, 24000, 15000);
    const navDeadline = clampInt(Math.round(budget * 0.65), 2000, 20000, 10000);
    const readDeadline = clampInt(budget - navDeadline - 1500, 1000, 20000, 4000);
    const silent = wantSilent(params);

    // Preferred path: the daemon already chose and validated a concrete search
    // URL, so honor it instead of asking chrome.search.query for the browser's
    // own default provider (which never returns results either).
    if (searchUrl) {
      const target = searchUrl.href;
      const label = searchSiteLabel(params.site, searchUrl.hostname);
      const res = newTab
        ? await handlers.open_tab({
            url: target,
            active: params.active !== false,
            silent: silent,
            deadline_ms: navDeadline,
          })
        : await handlers.navigate(
            Object.assign({}, params, { url: target, deadline_ms: navDeadline }),
          );
      const tabId = res && res.tab && typeof res.tab.id === 'number' ? res.tab.id : null;
      if (tabId === null) {
        throw makeError('tab_create_failed', 'search page opened but its tab was not reported', {
          sent: true,
          may_have_run: true,
        });
      }
      const read = await readSearchText(tabId, params.max_chars, readDeadline);
      return Object.assign(
        { query: query, engine: label, site: label, url: redactUrl(target) },
        res,
        read,
      );
    }

    // Default path (no daemon URL): the browser's own configured search engine.
    // Skipped in silent mode: chrome.search.query opens a tab in the user's
    // active/focused window, which silent mode must never do. The explicit
    // search-URL fallback below creates an inactive tab in the silent window
    // instead, so a silent search never steals focus.
    if (engine === 'default' && !silent && chrome.search && chrome.search.query) {
      const before = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
      const beforeId = before.length > 0 ? before[0].id : -1;
      let dispatched = false;
      let resultTab = null;
      try {
        await chrome.search.query({
          text: query,
          disposition: newTab ? 'NEW_TAB' : 'CURRENT_TAB',
        });
        dispatched = true;
        const start = Date.now();
        while (Date.now() - start < 3000) {
          const active = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
          if (active.length > 0 && (active[0].id !== beforeId || !newTab)) {
            resultTab = active[0];
            break;
          }
          await sleep(150);
        }
      } catch (_err) {
        // No default engine configured or the API refused: fall through to an
        // explicit Google URL search.
        dispatched = false;
      }
      if (resultTab) {
        if (newTab) await registerOwnTab(resultTab);
        await waitForTabComplete(resultTab.id, navDeadline);
        const fresh = await chrome.tabs.get(resultTab.id).catch(function () { return resultTab; });
        const finalUrl = fresh.url || fresh.pendingUrl || '';
        const read = await readSearchText(resultTab.id, params.max_chars, readDeadline);
        return Object.assign(
          {
            query: query,
            engine: 'default',
            site: searchSiteLabel('', hostnameOf(finalUrl)),
            sent: true,
            tab: tabSummary(fresh, newTab),
            url: redactUrl(finalUrl),
          },
          read,
        );
      }
      if (dispatched) {
        // The default provider accepted the query but no tab could be
        // identified: keep the old honest shape (no page text).
        return { query: query, engine: 'default', site: '', sent: true, tab: null };
      }
    }

    const urls = {
      google: 'https://www.google.com/search?q=' + encodeURIComponent(query),
      bing: 'https://www.bing.com/search?q=' + encodeURIComponent(query),
      duckduckgo: 'https://duckduckgo.com/?q=' + encodeURIComponent(query),
    };
    const key = urls[engine] ? engine : 'google';
    const url = urls[key];
    const res = newTab
      ? await handlers.open_tab({
          url: url,
          active: params.active !== false,
          silent: silent,
          deadline_ms: navDeadline,
        })
      : await handlers.navigate(
          Object.assign({}, params, { url: url, deadline_ms: navDeadline }),
        );
    const tabId = res && res.tab && typeof res.tab.id === 'number' ? res.tab.id : null;
    const read = tabId === null
      ? {
          text: null,
          total_chars: 0,
          truncated: false,
          text_error: { code: 'tab_not_reported', message: 'search tab was not reported' },
          may_have_run: true,
        }
      : await readSearchText(tabId, params.max_chars, readDeadline);
    return Object.assign({ query: query, engine: key, url: redactUrl(url) }, res, read);
  },

  async switch_tab(params) {
    if (wantSilent(params)) {
      // Switching tabs means activating one and focusing its window: the exact
      // two calls silent mode exists to avoid.
      throw silentUnsupported('switch_tab activates a tab and focuses its window');
    }
    const tabId = Number(params.tab_id);
    if (!Number.isFinite(tabId)) {
      throw makeError('invalid_tab', 'tab_id is required', { sent: false });
    }
    const tab = await chrome.tabs.update(tabId, { active: true });
    markAgentTab(tabId);
    try {
      await chrome.windows.update(tab.windowId, { focused: true });
    } catch (_e) {
      // focusing the window is best effort
    }
    return { tab: tabSummary(tab, false), sent: true };
  },

  async close_tab(params) {
    const tab = await resolveTab(params);
    await chrome.tabs.remove(tab.id);
    return { closed: true, tab_id: tab.id };
  },

  async go_back(params) {
    const tab = await resolveTab(params);
    await withTimeout(
      chrome.tabs.goBack(tab.id),
      5000,
      'navigation_sent_unknown',
      { sent: 'unknown', may_have_run: true },
    );
    return { tab_id: tab.id, sent: true };
  },

  async go_forward(params) {
    const tab = await resolveTab(params);
    await withTimeout(
      chrome.tabs.goForward(tab.id),
      5000,
      'navigation_sent_unknown',
      { sent: 'unknown', may_have_run: true },
    );
    return { tab_id: tab.id, sent: true };
  },

  async reload(params) {
    const tab = await resolveTab(params);
    await withTimeout(
      chrome.tabs.reload(tab.id),
      5000,
      'navigation_sent_unknown',
      { sent: 'unknown', may_have_run: true },
    );
    return { tab_id: tab.id, sent: true };
  },

  // Banner-free scroll: DOM scroll first (no debugger), trusted:true keeps the
  // CDP mouseWheel path (needed for sites whose scroll handlers require it).
  async scroll(params) {
    const tab = await resolveTab(params);
    const trusted = params.trusted === true;
    let resolvedTarget = null;
    let wheelX = 1;
    let wheelY = 1;

    // The daemon sends `direction` + a signed `amount`; explicit x/y deltas are
    // honored too when no direction was given.
    let scrollX = Math.abs(clampInt(params.x, -10000, 10000, 0));
    let scrollY = Math.abs(clampInt(params.y, -10000, 10000, 700));
    const direction = params.direction ? String(params.direction).trim().toLowerCase() : '';
    if (direction) {
      const amount = clampInt(params.amount, -10000, 10000, 0);
      const magnitude = Math.abs(amount) || 500;
      scrollX = 0;
      scrollY = 0;
      if (direction === 'up' || direction === 'top') scrollY = amount < 0 ? amount : -magnitude;
      else if (direction === 'down' || direction === 'bottom') scrollY = amount > 0 ? amount : magnitude;
      else if (direction === 'left') scrollX = amount < 0 ? amount : -magnitude;
      else if (direction === 'right') scrollX = amount > 0 ? amount : magnitude;
      else scrollY = magnitude;
      if (direction === 'top') scrollY = -Math.max(100000, magnitude);
      if (direction === 'bottom') scrollY = Math.max(100000, magnitude);
    }

    if (params.selector) {
      const snippet = await runInPage(tab.id, domScrollFn, [{ selector: String(params.selector) }], params.deadline_ms);
      if (snippet && snippet.ok === false) {
        if (snippet.reason === 'invalid_selector') {
          throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
        }
        if (snippet.reason === 'target_not_found') {
          throw makeError('target_not_found', 'scroll target not found', { sent: false });
        }
        throw makeError('scroll_failed', 'could not scroll the target into view', { sent: false });
      }
      if (snippet && snippet.point) {
        resolvedTarget = snippet.point;
        wheelX = snippet.point.x;
        wheelY = snippet.point.y;
      }
      if (!trusted && snippet && snippet.ok) {
        const base = {
          tab_id: tab.id,
          sent: true,
          may_have_run: true,
          method: 'dom',
          resolved_by: 'selector',
          scrolled: snippet.moved === true,
        };
        return resolvedTarget ? withScreenPoint(tab, base, resolvedTarget.x, resolvedTarget.y, params.deadline_ms) : base;
      }
    }

    if (!trusted) {
      const req = { dx: scrollX, dy: scrollY };
      if (Number.isFinite(Number(params.x)) && Number.isFinite(Number(params.y))) {
        req.x = Number(params.x);
        req.y = Number(params.y);
      }
      const res = await runInPage(tab.id, domScrollFn, [req], params.deadline_ms);
      if (res && res.ok === false) {
        throw makeError('scroll_failed', 'page scroll failed: ' + String(res.reason || 'unknown'), {
          sent: false,
        });
      }
      const base = {
        tab_id: tab.id,
        sent: true,
        may_have_run: true,
        method: 'dom',
        resolved_by: req.x !== undefined ? 'element_scroller' : 'window',
        scrolled: !!(res && res.moved),
        scroll_x: res && res.after ? res.after.x : undefined,
        scroll_y: res && res.after ? res.after.y : undefined,
      };
      if (res && res.moved === false) {
        base.possibly_ignored = true;
        base.note =
          'the page did not scroll: the document may not be scrollable here, or the site ' +
          'needs real wheel input (retry with trusted:true)';
      }
      if (resolvedTarget) {
        base.x = resolvedTarget.x;
        base.y = resolvedTarget.y;
        return withScreenPoint(tab, base, resolvedTarget.x, resolvedTarget.y, params.deadline_ms);
      }
      return base;
    }

    // trusted:true -> the original CDP wheel path, debugger attached per op.
    await withCdp(tab.id, async function () {
      await cdpSend(
        tab.id,
        'Input.dispatchMouseEvent',
        { type: 'mouseWheel', x: wheelX, y: wheelY, deltaX: scrollX, deltaY: scrollY },
        params.deadline_ms || 5000,
      );
      return null;
    });
    const base = {
      tab_id: tab.id,
      sent: true,
      may_have_run: true,
      method: 'cdp_wheel',
      trusted: true,
      banner_shown_while_attached: true,
    };
    if (resolvedTarget) {
      base.x = wheelX;
      base.y = wheelY;
      return withScreenPoint(tab, base, wheelX, wheelY, params.deadline_ms);
    }
    return base;
  },

  // Pure resolution for real-OS-mouse clicking: resolves exactly like click
  // (ref/selector/text/x/y) but dispatches NO input. Returns the viewport point
  // plus the page/window metrics the daemon needs for its own calibrated
  // physical-screen conversion (DPI/zoom cancel through the measured ratio).
  async resolve_screen(params) {
    const tab = await resolveTab(params);
    let x = Number(params.x);
    let y = Number(params.y);
    let resolvedBy = 'coordinates';
    let resolved = null;
    if (params.ref !== undefined && params.ref !== null) {
      const hit = await GeraldObserverHost.resolveForAction(tab.id, params.ref, 'click');
      x = Number(hit.point ? hit.point.x : (hit.rect ? hit.rect.x : 0));
      y = Number(hit.point ? hit.point.y : (hit.rect ? hit.rect.y : 0));
      resolvedBy = 'ref';
      resolved = { ref: String(params.ref), epoch: hit.epoch, scrolled: !!hit.scrolled };
      if (hit.obscuredBy) resolved.occluded_by = hit.obscuredBy;
    } else if (!Number.isFinite(x) || !Number.isFinite(y)) {
      let mode = '';
      let value = '';
      if (params.selector) {
        mode = 'selector';
        value = String(params.selector);
      } else if (params.text) {
        mode = 'text';
        value = String(params.text);
      } else {
        throw makeError('invalid_target', 'x/y, selector, text or ref is required', { sent: false });
      }
      const rect = await runInPage(tab.id, targetRectFn, [mode, value], params.deadline_ms);
      if (rect && rect.__error === 'invalid_selector') {
        throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
      }
      if (!rect) throw makeError('target_not_found', 'clickable target not found', { sent: false });
      x = rect.x;
      y = rect.y;
      resolvedBy = mode;
    }
    const metrics = await readPageMetrics(tab.id, params.deadline_ms);
    if (!metrics) {
      throw makeError('unscriptable_page', 'page metrics unavailable (chrome://, PDF, ...)', { sent: false });
    }
    return {
      tab_id: tab.id,
      viewport_x: x,
      viewport_y: y,
      resolved_by: resolvedBy,
      resolved: resolved || undefined,
      metrics: metrics,
      tab_title: tab.title || '',
      window_id: tab.windowId,
      url: tab.url || '',
    };
  },
  // Click. Default path is DOM (no debugger, no infobar); `trusted:true` uses
  // CDP Input.dispatchMouseEvent. `ref` resolves through the observer registry
  // and a stale ref is an honest `stale_ref` error with sent:false.
  async click(params) {
    const tab = await resolveTab(params);
    const trusted = params.trusted === true;
    const button = params.button || 'left';
    let x = Number(params.x);
    let y = Number(params.y);
    let resolvedBy = 'coordinates';
    let resolved = null;

    if (params.ref !== undefined && params.ref !== null) {
      const hit = await GeraldObserverHost.resolveForAction(tab.id, params.ref, 'click');
      x = Number(hit.point ? hit.point.x : (hit.rect ? hit.rect.x : 0));
      y = Number(hit.point ? hit.point.y : (hit.rect ? hit.rect.y : 0));
      resolvedBy = 'ref';
      resolved = { ref: String(params.ref), epoch: hit.epoch, scrolled: !!hit.scrolled };
      if (hit.obscuredBy) resolved.occluded_by = hit.obscuredBy;
    } else if (!Number.isFinite(x) || !Number.isFinite(y)) {
      let mode = '';
      let value = '';
      if (params.selector) {
        mode = 'selector';
        value = String(params.selector);
      } else if (params.text) {
        mode = 'text';
        value = String(params.text);
      } else {
        throw makeError('invalid_target', 'x/y, selector, text or ref is required', { sent: false });
      }
      const rect = await runInPage(tab.id, targetRectFn, [mode, value], params.deadline_ms);
      if (rect && rect.__error === 'invalid_selector') {
        throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
      }
      if (!rect) throw makeError('target_not_found', 'clickable target not found', { sent: false });
      x = rect.x;
      y = rect.y;
      resolvedBy = mode;
    }

    if (!trusted) {
      const req = { x: Math.round(x), y: Math.round(y) };
      const res = await runInPage(tab.id, domClickFn, [req], params.deadline_ms);
      if (!res || res.ok !== true) {
        const reason = res && res.reason ? String(res.reason) : 'click_failed';
        if (reason === 'invalid_selector') {
          throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
        }
        if (reason === 'not_found' || reason === 'no_element_at_point') {
          throw makeError('target_not_found', 'clickable target not found at the requested point', {
            sent: false,
          });
        }
        if (reason === 'file_input_requires_upload_api') {
          throw makeError('unsupported_target', 'file inputs need the upload API, not a click', {
            sent: false,
          });
        }
        if (reason === 'disabled') {
          throw makeError('element_disabled', 'the target element is disabled', { sent: false });
        }
        throw makeError('click_failed', 'the DOM click failed: ' + reason, { sent: false });
      }
      const base = {
        tab_id: tab.id,
        sent: true,
        may_have_run: true,
        method: 'dom_click',
        trusted: false,
        resolved_by: resolvedBy,
        target: { tag: res.tag, id: res.id || undefined, text: res.text || undefined },
        scrolled: res.scrolled === true,
        occluded: res.occluded === true,
        occluded_by: res.occluded_by || undefined,
        post_check: res.post_check,
        x: req.x,
        y: req.y,
      };
      if (resolved) Object.assign(base, resolved);
      if (!res.any_effect) {
        base.possibly_ignored = true;
        base.note =
          'DOM click dispatched but no observable effect (url/focus/state/scroll unchanged). ' +
          'The site may require trusted input: retry with trusted:true (Chrome briefly shows ' +
          'its debugging infobar while the click runs).';
      } else {
        base.note = 'DOM click (untrusted event). Pass trusted:true if the site ignores it.';
      }
      return withScreenPoint(tab, base, req.x, req.y, params.deadline_ms);
    }

    // trusted:true -> original CDP mouse path with a per-operation debugger hold.
    const px = Math.round(x);
    const py = Math.round(y);
    const payload = { x: px, y: py, button: button, clickCount: 1 };
    await withCdp(tab.id, async function () {
      await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mouseMoved' }, payload), params.deadline_ms || 5000);
      await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mousePressed' }, payload), params.deadline_ms || 5000);
      await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mouseReleased' }, payload), params.deadline_ms || 5000);
      return null;
    });
    const base = {
      tab_id: tab.id,
      sent: true,
      may_have_run: true,
      method: 'cdp_mouse',
      trusted: true,
      banner_shown_while_attached: true,
      resolved_by: resolvedBy,
      x: px,
      y: py,
    };
    if (resolved) Object.assign(base, resolved);
    return withScreenPoint(tab, base, px, py, params.deadline_ms);
  },

  // Typing. DOM path uses the native value setter + input/change events (so
  // React/Vue see it); trusted:true keeps CDP Input.insertText.
  async type_text(params) {
    const tab = await resolveTab(params);
    const text = String(params.text || '');
    if (!text) throw makeError('empty_text', 'text is required', { sent: false });
    const trusted = params.trusted === true;
    let point = null;
    let resolvedBy = 'active_element';
    let resolved = null;

    if (params.ref !== undefined && params.ref !== null) {
      const hit = await GeraldObserverHost.resolveForAction(tab.id, params.ref, 'type');
      point = { x: Number(hit.point.x), y: Number(hit.point.y) };
      resolvedBy = 'ref';
      resolved = { ref: String(params.ref), epoch: hit.epoch, scrolled: !!hit.scrolled };
    } else if (params.selector) {
      const rect = await runInPage(tab.id, targetRectFn, ['selector', String(params.selector)], params.deadline_ms);
      if (rect && rect.__error === 'invalid_selector') {
        throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
      }
      if (!rect) throw makeError('target_not_found', 'input target not found', { sent: false });
      point = { x: Math.round(rect.x), y: Math.round(rect.y) };
      resolvedBy = 'selector';
    }

    if (!trusted) {
      const req = { text: text, clear: params.clear === true };
      if (params.selector) req.selector = String(params.selector);
      if (point) {
        req.x = point.x;
        req.y = point.y;
      }
      const res = await runInPage(tab.id, domTypeFn, [req], params.deadline_ms);
      if (!res || res.ok !== true) {
        const reason = res && res.reason ? String(res.reason) : 'write_failed';
        if (reason === 'invalid_selector') {
          throw makeError('invalid_selector', 'selector could not be parsed', { sent: false });
        }
        if (reason === 'target_not_found' || reason === 'no_element_at_point') {
          throw makeError('target_not_found', 'no editable target was found', { sent: false });
        }
        if (reason === 'not_editable') {
          throw makeError('unsupported_target', 'the target element is not editable', { sent: false });
        }
        throw makeError('type_failed', 'typing into the page failed: ' + reason, {
          sent: 'unknown',
          may_have_run: true,
        });
      }
      const p = res.point || point;
      const base = {
        tab_id: tab.id,
        sent: true,
        may_have_run: true,
        method: 'dom_value',
        trusted: false,
        resolved_by: resolvedBy,
        tag: res.tag,
        scrolled: res.scrolled === true,
        typed_chars: text.length,
        note: 'DOM value setter + input/change events (untrusted). Pass trusted:true for real ' +
          'keystrokes (Chrome briefly shows its debugging infobar).',
      };
      if (resolved) Object.assign(base, resolved);
      if (p) {
        base.x = p.x;
        base.y = p.y;
        return withScreenPoint(tab, base, p.x, p.y, params.deadline_ms);
      }
      return base;
    }

    // trusted:true -> CDP. Selector-driven typing first clicks the field.
    let focusedPoint = point;
    await withCdp(tab.id, async function () {
      if (focusedPoint) {
        const pt = { x: focusedPoint.x, y: focusedPoint.y, button: 'left', clickCount: 1 };
        await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mouseMoved' }, pt), 5000);
        await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mousePressed' }, pt), 5000);
        await cdpSend(tab.id, 'Input.dispatchMouseEvent', Object.assign({ type: 'mouseReleased' }, pt), 5000);
      }
      await cdpSend(tab.id, 'Input.insertText', { text: text }, params.deadline_ms || 8000);
      return null;
    });
    const base = {
      tab_id: tab.id,
      sent: true,
      may_have_run: true,
      method: 'cdp_insert_text',
      trusted: true,
      banner_shown_while_attached: true,
      resolved_by: resolvedBy,
      typed_chars: text.length,
    };
    if (resolved) Object.assign(base, resolved);
    if (focusedPoint) {
      // Never echo the typed text; only the bounded numeric screen point.
      base.x = focusedPoint.x;
      base.y = focusedPoint.y;
      return withScreenPoint(tab, base, focusedPoint.x, focusedPoint.y, params.deadline_ms);
    }
    return base;
  },

  // Keys. DOM path synthesizes keydown/keypress/keyup on the focused element
  // (Enter inside a form falls back to form.requestSubmit()); trusted:true uses
  // CDP Input.dispatchKeyEvent for real browser default actions.
  async press_key(params) {
    const tab = await resolveTab(params);
    const key = String(params.key || '');
    if (!key) throw makeError('invalid_key', 'key is required', { sent: false });
    const code = params.code ? String(params.code) : key;
    const modifiers = Array.isArray(params.modifiers) ? params.modifiers.map(String) : [];
    const trusted = params.trusted === true;

    if (!trusted) {
      const res = await runInPage(
        tab.id,
        domKeyFn,
        [{ key: key, code: code, modifiers: modifiers }],
        params.deadline_ms,
      );
      if (!res || res.ok !== true) {
        throw makeError('key_failed', 'the key event could not be dispatched', { sent: false });
      }
      const base = {
        tab_id: tab.id,
        sent: true,
        may_have_run: true,
        method: 'dom_key',
        trusted: false,
        target: res.target,
        default_prevented: res.default_prevented === true,
        submit_attempted: res.submit_attempted === true,
        note: res.note,
      };
      if (!res.default_prevented && !res.submit_attempted && key === 'Enter') {
        base.possibly_ignored = true;
        base.note = 'Enter produced no default action here; click the submit control or retry with trusted:true';
      }
      return base;
    }

    await withCdp(tab.id, async function () {
      await cdpSend(tab.id, 'Input.dispatchKeyEvent', { type: 'keyDown', key: key, code: code }, params.deadline_ms || 5000);
      await cdpSend(tab.id, 'Input.dispatchKeyEvent', { type: 'keyUp', key: key, code: code }, params.deadline_ms || 5000);
      return null;
    });
    return {
      tab_id: tab.id,
      sent: true,
      may_have_run: true,
      method: 'cdp_key',
      trusted: true,
      banner_shown_while_attached: true,
    };
  },

  // -------------------------------------------------------------------------
  // Window / workspace control (Gerald's own tabs + best-effort geometry)
  // -------------------------------------------------------------------------

  // Read-only: every normal browser window with Gerald/foreign tab counts.
  async list_windows() {
    const [state, own, all] = await Promise.all([
      getState(),
      getOwnTabs(),
      chrome.windows.getAll({ populate: true, windowTypes: ['normal'] }),
    ]);
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    const geraldWindowId = await ensureGeraldWindowId();
    const silentWin = await peekSilentWindow();
    const silentWindowId = silentWin ? silentWin.id : null;
    const windows = (all || []).map(function (win) {
      const summary = windowSummary(win, win.tabs || [], ownIds);
      summary.gerald_window = geraldWindowId !== null && win.id === geraldWindowId;
      summary.silent_window = silentWindowId !== null && win.id === silentWindowId;
      return summary;
    });
    return {
      windows: windows,
      gerald_window_id: geraldWindowId,
      silent_window_id: silentWindowId,
      count: windows.length,
    };
  },

  // Read-only: one window summary plus its tab ids.
  async get_window(params) {
    const requested = numOrNull(params.window_id);
    let windowId = requested === null ? await ensureGeraldWindowId() : Math.trunc(requested);
    if (windowId === null) {
      const focused = await chrome.windows.getLastFocused({ windowTypes: ['normal'] });
      windowId = focused && typeof focused.id === 'number' ? focused.id : null;
    }
    if (windowId === null) {
      throw makeError('window_not_found', 'no browser window is available', { sent: false });
    }
    let win;
    try {
      win = await chrome.windows.get(windowId, { populate: true });
    } catch (_e) {
      throw makeError('window_not_found', 'window ' + windowId + ' does not exist', { sent: false });
    }
    if (!win || !isNormalWindow(win)) {
      throw makeError('window_not_found', 'window ' + windowId + ' is not a normal window', {
        sent: false,
      });
    }
    const state = await getState();
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    const tabs = win.tabs || [];
    const summary = windowSummary(win, tabs, ownIds);
    summary.gerald_window = numOrNull(state.geraldWindowId) === win.id;
    if (numOrNull(state.silentWindowId) === win.id || (await readSilentWindowId()) === win.id) {
      summary.silent_window = true;
    }
    return {
      window: summary,
      tab_ids: tabs.map(function (t) { return t.id; }),
      gerald_tab_ids: tabs.filter(function (t) { return ownIds.has(t.id); }).map(function (t) { return t.id; }),
    };
  },

  // Read-only: bounded numeric page/window/viewport metrics only.
  async tab_metrics(params) {
    const tab = await resolveTab(params);
    const metrics = await readPageMetrics(tab.id, params.deadline_ms);
    const win = await windowBoundsOf(tab.windowId);
    if (!metrics && !win) {
      throw makeError('metrics_unavailable', 'no metrics could be read for this tab', {
        sent: false,
      });
    }
    return {
      tab_id: tab.id,
      window_id: tab.windowId,
      window: win,
      page: metrics,
      screen_point_approx: true,
    };
  },

  // Mutating: mirrors chrome.windows.update with a normalized payload.
  async window_update(params) {
    const requested = numOrNull(params.window_id);
    const windowId = requested === null ? await ensureGeraldWindowId() : Math.trunc(requested);
    if (windowId === null) {
      throw makeError('window_not_found', 'no Gerald browser window to update', { sent: false });
    }
    // The silent window may only be re-minimized: anything that would show,
    // focus or reposition it is refused rather than silently dropped.
    const silentId = await readSilentWindowId();
    if (silentId !== null && silentId === windowId) {
      const wantsMinimized =
        params.state !== undefined &&
        params.state !== null &&
        /^(minimized|minimize)$/i.test(String(params.state).trim());
      const touchesLayout = ['left', 'top', 'width', 'height'].some(function (k) {
        return numOrNull(params[k]) !== null;
      });
      if (!wantsMinimized || touchesLayout || params.focused === true) {
        throw silentUnsupported(
          'the silent window is never shown, focused, restored or repositioned; only state:"minimized" is allowed',
        );
      }
    }
    let before;
    try {
      before = await chrome.windows.get(windowId);
    } catch (_e) {
      throw makeError('window_not_found', 'window ' + windowId + ' does not exist', { sent: false });
    }
    if (!isNormalWindow(before)) {
      throw makeError('window_not_found', 'window ' + windowId + ' is not a normal window', {
        sent: false,
      });
    }
    const update = normalizeWindowUpdate(params);
    let after;
    try {
      after = await withTimeout(chrome.windows.update(windowId, update), 6000, 'window_update_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
    } catch (err) {
      if (err && err.code) throw err;
      throw makeError('window_update_failed', String(err && err.message ? err.message : err), {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    let tabs = [];
    try {
      tabs = await chrome.tabs.query({ windowId: windowId });
    } catch (_e) {
      tabs = [];
    }
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    const summary = windowSummary(after, tabs, ownIds);
    return {
      window: summary,
      before: windowBoundsSummary(before),
      applied: update,
      sent: true,
      may_have_run: true,
    };
  },

  // Mutating: create a normal window with optional url/bounds/focus.
  async window_create(params) {
    const url = params.url ? normalWindowUrl(params.url) : '';
    const bounds = normalizeWindowBounds(params);
    if (wantSilent(params)) {
      // Silent: never a new visible window and never `focused`. The request is
      // served by the one dedicated silent window: its URL becomes an inactive
      // tab there, and any bounds/focus request is ignored by design.
      const silentWin = await getSilentWindow();
      const targetUrl = url || 'about:blank';
      const tab = await createTabInAvailableWindow(targetUrl, false, silentWin.id);
      await registerOwnTab(tab);
      const fresh = await chrome.tabs.get(tab.id).catch(function () { return tab; });
      const silentTabs = await chrome.tabs.query({ windowId: silentWin.id }).catch(function () { return []; });
      return {
        window: windowSummary(silentWin, silentTabs, new Set([tab.id])),
        tab: tabSummary(fresh, true),
        silent: true,
        note: 'silent mode: no new window was created; the url opened as an inactive tab in the silent window',
        sent: true,
        may_have_run: true,
      };
    }
    const create = Object.assign({ type: 'normal', focused: params.focused === true }, bounds);
    if (url) create.url = url;
    let created;
    try {
      created = await withTimeout(chrome.windows.create(create), 8000, 'window_create_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
    } catch (err) {
      if (err && err.code) throw err;
      throw makeError('window_create_failed', String(err && err.message ? err.message : err), {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    if (!created || typeof created.id !== 'number') {
      throw makeError('window_create_failed', 'browser window was not reported', {
        sent: true,
        may_have_run: true,
      });
    }
    if (params.adopt === true) {
      // Explicit opt-in only: register the newly created window as Gerald's.
      await rememberGeraldWindow(created.id);
    }
    let tabs = [];
    try {
      tabs = await chrome.tabs.query({ windowId: created.id });
    } catch (_e) {
      tabs = created.tabs || [];
    }
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    return { window: windowSummary(created, tabs, ownIds), sent: true, may_have_run: true };
  },

  // Mutating and high risk: close a window only when it is Gerald's
  // (every tab in it is Gerald-owned), unless allow_foreign:true is explicit.
  async window_close(params) {
    const requested = numOrNull(params.window_id);
    const windowId = requested === null ? await ensureGeraldWindowId() : Math.trunc(requested);
    if (windowId === null) {
      throw makeError('window_not_found', 'no Gerald browser window to close', { sent: false });
    }
    let win;
    try {
      win = await chrome.windows.get(windowId, { populate: true });
    } catch (_e) {
      throw makeError('window_not_found', 'window ' + windowId + ' does not exist', { sent: false });
    }
    if (!win || !isNormalWindow(win)) {
      throw makeError('window_not_found', 'window ' + windowId + ' is not a normal window', {
        sent: false,
      });
    }
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    let tabs = win.tabs || [];
    if (tabs.length === 0) {
      try {
        tabs = await chrome.tabs.query({ windowId: windowId });
      } catch (_e) {
        tabs = [];
      }
    }
    const foreign = tabs.filter(function (t) { return !ownIds.has(t.id); });
    const allowForeign = params.allow_foreign === true;
    if (foreign.length > 0 && !allowForeign) {
      throw makeError(
        'window_not_owned',
        'window ' + windowId + ' contains ' + foreign.length + ' non-Gerald tab(s); pass allow_foreign:true to close it anyway',
        { sent: false },
      );
    }
    if (tabs.length === 0 && !allowForeign) {
      throw makeError('window_not_owned', 'window ' + windowId + ' holds no Gerald tabs', {
        sent: false,
      });
    }
    try {
      await withTimeout(chrome.windows.remove(windowId), 6000, 'window_close_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
    } catch (err) {
      if (err && err.code) throw err;
      throw makeError('window_close_failed', String(err && err.message ? err.message : err), {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    const state = await getState();
    if (numOrNull(state.geraldWindowId) === windowId) await setState({ geraldWindowId: null });
    // The silent window is allowed to be closed (it is Gerald's own, minimized
    // and never focused); drop the cached id so the next silent op recreates it.
    let closedSilentWindow = false;
    if ((await readSilentWindowId()) === windowId) {
      await clearSilentWindow();
      closedSilentWindow = true;
    }
    const out = {
      closed: true,
      window_id: windowId,
      closed_tabs: tabs.map(function (t) { return t.id; }),
      foreign_tabs_closed: foreign.map(function (t) { return t.id; }),
      sent: true,
      may_have_run: true,
    };
    if (closedSilentWindow) out.silent_window_closed = true;
    return out;
  },

  // Mutating: move Gerald-owned tabs into the dedicated Gerald window.
  async detach_tabs(params) {
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    const requested = Array.isArray(params.tab_ids)
      ? params.tab_ids.map(function (v) { return numOrNull(v); }).filter(function (v) { return v !== null; }).map(Math.trunc)
      : null;
    const targets = requested === null ? own.map(function (t) { return t.id; }) : requested;
    if (targets.length === 0) {
      throw makeError('no_gerald_tabs', 'no Gerald-owned tabs are open', { sent: false });
    }
    const foreign = targets.filter(function (id) { return !ownIds.has(id); });
    if (foreign.length > 0) {
      throw makeError(
        'tab_not_owned',
        'refusing to move non-Gerald tab(s): ' + foreign.slice(0, 10).join(', '),
        { sent: false },
      );
    }
    const silent = wantSilent(params);
    let targetWindowId;
    let targetCreated = false;
    let targetWindow = null;
    if (silent) {
      // Silent: Gerald's tabs are consolidated into the silent window, not into
      // a visible Gerald window. Moving a tab never activates it.
      targetWindow = await getSilentWindow();
      targetWindowId = targetWindow.id;
      targetCreated = false;
    } else {
      const target = await ensureGeraldWindow({ create: true });
      if (!target.window) {
        throw makeError('window_not_found', 'no Gerald window could be prepared', { sent: false });
      }
      targetWindowId = target.window.id;
      targetWindow = target.window;
      targetCreated = target.created;
    }
    const moved = [];
    const skipped = [];
    for (const tabId of targets) {
      try {
        const tab = await chrome.tabs.get(tabId);
        if (tab.windowId === targetWindowId) {
          skipped.push(tabId);
          continue;
        }
        await chrome.tabs.move(tabId, { windowId: targetWindowId, index: -1 });
        moved.push(tabId);
      } catch (_e) {
        skipped.push(tabId);
      }
    }
    // Keep the ownership registry in sync with where the tabs now live.
    const refreshed = [];
    for (const entry of (await getState()).ownTabs) {
      try {
        const tab = await chrome.tabs.get(entry.tabId);
        refreshed.push({ tabId: tab.id, windowId: tab.windowId });
      } catch (_e) {
        // tab went away
      }
    }
    await setState(silent
      ? { ownTabs: refreshed }
      : { ownTabs: refreshed, geraldWindowId: targetWindowId });
    let tabs = [];
    try {
      tabs = await chrome.tabs.query({ windowId: targetWindowId });
    } catch (_e) {
      tabs = [];
    }
    const out = {
      window: windowSummary(targetWindow, tabs, ownIds),
      gerald_window_id: targetWindowId,
      created_window: targetCreated,
      moved_tabs: moved,
      skipped_tabs: skipped,
      sent: true,
      may_have_run: moved.length > 0,
    };
    if (silent) {
      out.silent = true;
      out.silent_window_id = targetWindowId;
      // The variants below read this to know the tabs went to the silent window.
      out.window.silent_window = true;
    }
    return out;
  },

  // Mutating: move one Gerald-owned tab between windows/indices.
  async move_tab(params) {
    const tabId = numOrNull(params.tab_id);
    if (tabId === null) {
      throw makeError('invalid_tab', 'tab_id is required', { sent: false });
    }
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    if (!ownIds.has(Math.trunc(tabId))) {
      throw makeError('tab_not_owned', 'tab ' + Math.trunc(tabId) + ' is not Gerald-owned', {
        sent: false,
      });
    }
    let tab;
    try {
      tab = await chrome.tabs.get(Math.trunc(tabId));
    } catch (_e) {
      throw makeError('tab_not_found', 'tab ' + Math.trunc(tabId) + ' does not exist', {
        sent: false,
      });
    }
    const silent = wantSilent(params);
    let windowId;
    if (silent) {
      // Silent: an explicit window_id is honored only when it IS the silent
      // window; otherwise the tab goes to the silent window.
      const silentWin = await getSilentWindow();
      const requestedId = numOrNull(params.window_id) === null
        ? silentWin.id
        : clampInt(params.window_id, 0, 2147483647, silentWin.id);
      if (requestedId !== silentWin.id) {
        throw silentUnsupported(
          'silent mode only moves tabs into the silent window (' + silentWin.id + ')',
        );
      }
      windowId = silentWin.id;
    } else {
      windowId = numOrNull(params.window_id) === null
        ? await ensureGeraldWindowId()
        : clampInt(params.window_id, 0, 2147483647, 0);
    }
    if (windowId === null) {
      throw makeError('window_not_found', 'no Gerald window to move the tab into', { sent: false });
    }
    const dest = await liveWindow(windowId);
    if (!dest) {
      throw makeError('window_not_found', 'window ' + windowId + ' does not exist', { sent: false });
    }
    const move = { windowId: windowId };
    if (params.index !== undefined && params.index !== null) {
      const idx = numOrNull(params.index);
      // -1 means "append" for chrome.tabs.move; clamp positive indices.
      move.index = idx !== null && idx < 0 ? -1 : clampInt(params.index, 0, 10000, 0);
    }
    let moved;
    try {
      moved = await withTimeout(chrome.tabs.move(tab.id, move), 6000, 'tab_move_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
    } catch (err) {
      if (err && err.code) throw err;
      throw makeError('tab_move_failed', String(err && err.message ? err.message : err), {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    const fresh = Array.isArray(moved) ? moved[0] : moved;
    const updated = [];
    for (const entry of (await getState()).ownTabs) {
      try {
        const t = await chrome.tabs.get(entry.tabId);
        updated.push({ tabId: t.id, windowId: t.windowId });
      } catch (_e) {
        // gone
      }
    }
    await setState({ ownTabs: updated });
    const out = {
      tab_id: tab.id,
      from_window_id: tab.windowId,
      window_id: fresh && typeof fresh.windowId === 'number' ? fresh.windowId : windowId,
      index: fresh && typeof fresh.index === 'number' ? fresh.index : null,
      sent: true,
      may_have_run: true,
    };
    if (silent) out.silent = true;
    return out;
  },

  // Mutating (low impact): focus the Gerald window or a supplied normal one.
  async focus_window(params) {
    if (wantSilent(params)) {
      // chrome.windows.update({focused:true}) is the focus theft silent mode
      // exists to prevent.
      throw silentUnsupported('focus_window raises and focuses a browser window');
    }
    const requested = numOrNull(params.window_id);
    let windowId = requested === null ? await ensureGeraldWindowId() : Math.trunc(requested);
    if (windowId === null) {
      throw makeError('window_not_found', 'no browser window to focus', { sent: false });
    }
    let win;
    try {
      win = await chrome.windows.get(windowId);
    } catch (_e) {
      throw makeError('window_not_found', 'window ' + windowId + ' does not exist', { sent: false });
    }
    if (!isNormalWindow(win)) {
      throw makeError('window_not_found', 'window ' + windowId + ' is not a normal window', {
        sent: false,
      });
    }
    let focused;
    try {
      focused = await withTimeout(chrome.windows.update(windowId, { focused: true }), 6000, 'window_focus_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
    } catch (err) {
      if (err && err.code) throw err;
      throw makeError('window_focus_failed', String(err && err.message ? err.message : err), {
        sent: 'unknown',
        may_have_run: true,
      });
    }
    let tabs = [];
    try {
      tabs = await chrome.tabs.query({ windowId: windowId });
    } catch (_e) {
      tabs = [];
    }
    const own = await getOwnTabs();
    const ownIds = new Set(own.map(function (t) { return t.id; }));
    return {
      window: windowSummary(focused || win, tabs, ownIds),
      sent: true,
      may_have_run: true,
    };
  },

  // Best-effort restore of the last workspace_arrange geometry.
  async restore_windows(params) {
    if (wantSilent(params)) {
      // Restoring an arrangement un-minimizes and repositions visible windows.
      throw silentUnsupported('restore_windows repositions and un-minimizes visible windows');
    }
    const state = await getState();
    const arrangement = state.lastArrangement;
    if (!arrangement || typeof arrangement !== 'object') {
      throw makeError('no_arrangement', 'no previous workspace arrangement was recorded', {
        sent: false,
      });
    }
    const restored = [];
    const skipped = [];
    const entries = [];
    if (numOrNull(arrangement.gerald_window_id) !== null && arrangement.gerald_bounds) {
      entries.push({ role: 'gerald', window_id: Math.trunc(arrangement.gerald_window_id), bounds: arrangement.gerald_bounds });
    }
    if (numOrNull(arrangement.original_window_id) !== null && arrangement.original_bounds) {
      entries.push({ role: 'original', window_id: Math.trunc(arrangement.original_window_id), bounds: arrangement.original_bounds });
    }
    for (const entry of entries) {
      const win = await liveWindow(entry.window_id);
      if (!win) {
        skipped.push({ role: entry.role, window_id: entry.window_id, reason: 'window_gone' });
        continue;
      }
      const update = {};
      for (const key of ['left', 'top', 'width', 'height']) {
        const n = numOrNull(entry.bounds[key]);
        if (n === null) continue;
        update[key] =
          key === 'width' || key === 'height'
            ? clampInt(n, MIN_WINDOW_SIZE, MAX_WINDOW_SIZE, MIN_WINDOW_SIZE)
            : clampInt(n, -MAX_WINDOW_SIZE, MAX_WINDOW_SIZE, 0);
      }
      update.state = 'normal';
      try {
        await withTimeout(chrome.windows.update(entry.window_id, update), 6000, 'window_restore_timeout', {
          sent: 'unknown',
          may_have_run: true,
        });
        restored.push({ role: entry.role, window_id: entry.window_id, bounds: windowBoundsSummary(update) });
      } catch (_e) {
        skipped.push({ role: entry.role, window_id: entry.window_id, reason: 'update_failed' });
      }
    }
    return {
      restored: restored,
      skipped: skipped,
      sent: restored.length > 0,
      may_have_run: restored.length > 0,
    };
  },

  // High risk: isolate Gerald's tabs on one side, keep the user's original
  // window on the other. Never closes or minimizes a foreign window.
  async workspace_arrange(params) {
    if (wantSilent(params)) {
      // Arranging tiles the user's own window and un-minimizes Gerald's: the
      // opposite of silent browsing.
      throw silentUnsupported('workspace_arrange repositions and un-minimizes visible windows');
    }
    const sideRaw = String(params.side === undefined || params.side === null ? 'left' : params.side)
      .trim()
      .toLowerCase();
    const side = sideRaw === 'right' ? 'right' : 'left';
    const ratio = Math.max(0.25, Math.min(0.75, numOrNull(params.split) === null ? 0.5 : Number(params.split)));

    const notes = [];
    const ownTabs = await getOwnTabs();
    const ownIds = new Set(ownTabs.map(function (t) { return t.id; }));
    const candidates = await geraldWindowCandidates(ownTabs);
    const pure = candidates.filter(function (c) { return c.foreign.length === 0; });
    const enclosing = candidates.filter(function (c) { return c.foreign.length > 0; });

    // Where Gerald's tabs currently are: a pure Gerald window (or the
    // dedicated id), otherwise the window that has to be split by detaching.
    let geraldWindowBefore = null;
    const stateBefore = await getState();
    const trackedId = numOrNull(stateBefore.geraldWindowId);
    if (trackedId !== null) {
      const tracked = await liveWindow(trackedId);
      if (tracked) geraldWindowBefore = tracked;
    }
    if (!geraldWindowBefore && pure.length > 0) {
      geraldWindowBefore = pure.sort(function (a, b) { return b.tabs.length - a.tabs.length; })[0].window;
    }
    if (!geraldWindowBefore && enclosing.length > 0) {
      geraldWindowBefore = enclosing[0].window;
      notes.push('detached_gerald_tabs_from_original_window');
    }

    // The window to keep on the opposite side: the user's window that
    // originally held Gerald's tabs, else the focused normal window.
    let originalWindow = enclosing.length > 0 ? enclosing[0].window : null;
    if (!originalWindow) {
      try {
        const focused = await chrome.windows.getLastFocused({ windowTypes: ['normal'] });
        if (focused && !(geraldWindowBefore && focused.id === geraldWindowBefore.id)) {
          originalWindow = focused;
        }
      } catch (_e) {
        originalWindow = null;
      }
    }
    const originalBoundsBefore = originalWindow ? windowBoundsSummary(originalWindow) : null;
    const geraldBoundsBefore = geraldWindowBefore ? windowBoundsSummary(geraldWindowBefore) : null;

    // Ensure the dedicated Gerald window and move every Gerald tab into it.
    const target = await ensureGeraldWindow({ create: true });
    if (!target.window) {
      throw makeError('window_not_found', 'no Gerald window could be prepared', { sent: false });
    }
    const geraldWindow = target.window;
    const movedTabs = [];
    for (const tab of ownTabs) {
      try {
        if (tab.windowId === geraldWindow.id) continue;
        await chrome.tabs.move(tab.id, { windowId: geraldWindow.id, index: -1 });
        movedTabs.push(tab.id);
      } catch (_e) {
        notes.push('tab_move_failed:' + tab.id);
      }
    }
    const updatedOwn = [];
    for (const entry of stateBefore.ownTabs) {
      try {
        const t = await chrome.tabs.get(entry.tabId);
        updatedOwn.push({ tabId: t.id, windowId: t.windowId });
      } catch (_e) {
        // gone
      }
    }
    await setState({ ownTabs: updatedOwn, geraldWindowId: geraldWindow.id });

    const workArea = await resolveWorkArea(params);
    if (!workArea) {
      throw makeError('work_area_unavailable', 'no screen bounds were supplied or inferable', {
        sent: false,
      });
    }
    if (workArea.source !== 'args') notes.push('work_area_inferred_from_window_bounds');
    const halves = splitRects(workArea, ratio);
    const geraldRect = side === 'left' ? halves.left : halves.right;
    const otherRect = side === 'left' ? halves.right : halves.left;

    const applied = [];
    try {
      await withTimeout(chrome.windows.update(geraldWindow.id, Object.assign({ state: 'normal' }, geraldRect)), 6000, 'window_arrange_timeout', {
        sent: 'unknown',
        may_have_run: true,
      });
      applied.push({ role: 'gerald', window_id: geraldWindow.id, bounds: geraldRect });
    } catch (_e) {
      notes.push('gerald_window_position_failed');
    }

    let originalAfter = null;
    if (originalWindow && originalWindow.id !== geraldWindow.id) {
      try {
        await withTimeout(
          chrome.windows.update(originalWindow.id, Object.assign({ state: 'normal' }, otherRect)),
          6000,
          'window_arrange_timeout',
          { sent: 'unknown', may_have_run: true },
        );
        applied.push({ role: 'original', window_id: originalWindow.id, bounds: otherRect });
        originalAfter = await windowBoundsOf(originalWindow.id);
      } catch (_e) {
        notes.push('original_window_position_failed');
      }
    } else if (originalWindow && originalWindow.id === geraldWindow.id) {
      notes.push('original_window_is_gerald_window');
    } else {
      notes.push('no_original_window_found');
    }

    const arrangement = {
      at: Date.now(),
      side: side,
      split: halves.ratio,
      work_area: workArea,
      gerald_window_id: geraldWindow.id,
      gerald_bounds: geraldRect,
      gerald_bounds_before: geraldBoundsBefore,
      original_window_id: originalWindow ? originalWindow.id : null,
      original_bounds: otherRect,
      original_bounds_before: originalBoundsBefore,
      moved_tabs: movedTabs,
      created_window: target.created,
    };
    await setState({ lastArrangement: arrangement, geraldWindowId: geraldWindow.id });

    let geraldTabs = [];
    try {
      geraldTabs = await chrome.tabs.query({ windowId: geraldWindow.id });
    } catch (_e) {
      geraldTabs = [];
    }
    const geraldAfter = await windowBoundsOf(geraldWindow.id);
    return {
      gerald_window: Object.assign(windowSummary(geraldWindow, geraldTabs, ownIds), {
        bounds: geraldAfter || geraldRect,
        bounds_before: geraldBoundsBefore,
      }),
      original_window: originalWindow
        ? {
            id: originalWindow.id,
            bounds: originalAfter || otherRect,
            bounds_before: originalBoundsBefore,
          }
        : null,
      moved_tabs: movedTabs,
      created_window: target.created,
      side: side,
      split: halves.ratio,
      work_area: workArea,
      applied: applied,
      notes: notes,
      sent: true,
      may_have_run: true,
    };
  },

  async evaluate(params) {
    const state = await getState();
    if (!state.evalEnabled) {
      throw makeError('eval_disabled', 'browser_evaluate is disabled; enable it in the Gerald popup', {
        sent: false,
      });
    }
    const tab = await resolveTab(params);
    const code = String(params.code || params.script || '');
    if (!code) throw makeError('empty_code', 'code is required', { sent: false });
    const value = await evalWithCdp(tab.id, code, params.deadline_ms || 12000);
    return { tab_id: tab.id, result: value, sent: true, may_have_run: true };
  },
};

// ---------------------------------------------------------------------------
// Automatic pairing: watch for Gerald's local setup guide URL
// ---------------------------------------------------------------------------
//
// Gerald's setup helper serves a token-free guide from a transient loopback
// server and opens it with the fragment `#gerald-pair=<single-use code>`. The
// extension is the only listener that reacts to that URL: it closes the tab,
// hands the code to the offscreen document, and the code is redeemed on a
// throwaway loopback WebSocket for the durable token (which then goes straight
// into chrome.storage.local from this worker). The durable token is never in
// the guide page, a tool result, an audit log or this source file.
//
// `chrome.tabs.onUpdated` is registered synchronously at top level (MV3 rule:
// a listener registered after an await is missed when the worker restarts),
// plus a one-time tabs.query sweep for the case where the worker was asleep
// when the guide opened.

const PAIR_DEDUPE_MAX = 16;
const handledPairingCodes = new Set();

function rememberPairingCode(code) {
  handledPairingCodes.add(code);
  while (handledPairingCodes.size > PAIR_DEDUPE_MAX) {
    const oldest = handledPairingCodes.values().next().value;
    handledPairingCodes.delete(oldest);
  }
}

// The one-time code is 32 hex chars (16 random bytes); accept a modest range
// so a future longer code keeps working without widening this to junk.
const PAIRING_CODE_RE = /^[0-9a-fA-F]{16,128}$/;

// Extract {code, bridgePort} from a Gerald setup guide URL, or null.
//
// Accepted shapes (deliberately narrow - this is a secret-bearing URL):
//   http://127.0.0.1:PORT/setup#gerald-pair=CODE
//   http://localhost:PORT/setup#gerald-pair=CODE
//   file:///.../setup.html#gerald-pair=CODE         (manual fallback guide)
// The `?gerald-pair=` query form is tolerated too, because a fragment can be
// dropped by a redirect. Only an explicit `bridge`/`bridge_port` query param
// may override the bridge port: the guide server's own port is ephemeral and
// must never be mistaken for the bridge's port.
function parsePairingUrl(rawUrl) {
  const input = String(rawUrl || '');
  if (!input) return null;
  let url;
  try {
    url = new URL(input);
  } catch (_e) {
    return null;
  }
  const proto = url.protocol;
  const fileName = url.pathname.split('/').pop() || '';
  const isLoopbackGuide =
    (proto === 'http:' || proto === 'https:') &&
    (url.hostname === '127.0.0.1' || url.hostname === 'localhost') &&
    /^\/setup(?:\.html)?\/?$/i.test(url.pathname);
  const isFileGuide = proto === 'file:' && /^setup\.html$/i.test(fileName) &&
    /browser_extension|gerald/i.test(url.pathname);
  if (!isLoopbackGuide && !isFileGuide) return null;

  let code = '';
  const hash = String(url.hash || '').replace(/^#/, '');
  if (hash) {
    if (hash.indexOf('gerald-pair=') === 0) {
      code = hash.slice('gerald-pair='.length);
    } else {
      try {
        code = new URLSearchParams(hash).get('gerald-pair') || '';
      } catch (_e) {
        code = '';
      }
    }
  }
  if (!code) code = url.searchParams.get('gerald-pair') || '';
  code = String(code || '').trim();
  if (!PAIRING_CODE_RE.test(code)) return null;

  let bridgePort = 0;
  for (const key of ['bridge', 'bridge_port', 'bridgePort']) {
    const raw = url.searchParams.get(key);
    if (!raw) continue;
    const n = Number(raw);
    if (Number.isFinite(n) && n >= 1 && n <= 65535) {
      bridgePort = Math.trunc(n);
      break;
    }
  }
  return { code: code, bridgePort: bridgePort };
}

let pairingInFlight = false;

async function bridgePortForPairing(explicit) {
  if (explicit) return explicit;
  const settings = await getSettings();
  const port = Number(settings.port);
  return port >= 1 && port <= 65535 ? port : CFG.defaultPort;
}

async function handlePairingUrl(tabId, rawUrl) {
  const parsed = parsePairingUrl(rawUrl);
  if (!parsed) return false;
  if (handledPairingCodes.has(parsed.code)) return false;

  const state = await getState();
  if (state.paused) {
    // Pause is the kill switch: no pairing socket, no settings write. The code
    // stays unclaimed so a resume + guide reload can still pair.
    return false;
  }
  if (pairingInFlight) return false;

  rememberPairingCode(parsed.code);
  pairingInFlight = true;

  // The guide has done its job; close it so the code does not linger in a tab.
  if (typeof tabId === 'number' && tabId >= 0) {
    chrome.tabs.remove(tabId).catch(function () {});
  }

  try {
    const port = await bridgePortForPairing(parsed.bridgePort);
    await ensureOffscreenDocument();
    await notifyOffscreen({ type: 'pair', pairingCode: parsed.code, port: port });
    // If the offscreen document vanished mid-flight (sendMessage swallow in
    // notifyOffscreen), do not leave the gate stuck shut forever.
    setTimeout(function () { pairingInFlight = false; }, 15000);
    return true;
  } catch (_err) {
    pairingInFlight = false;
    return false;
  }
}

function onTabUpdatedForPairing(tabId, changeInfo, tab) {
  const candidate = (changeInfo && changeInfo.url) || (tab && tab.url) || '';
  if (!candidate) return;
  handlePairingUrl(tabId, candidate).catch(function () {});
}

// Synchronous top-level registration (MV3): never move this inside a promise.
chrome.tabs.onUpdated.addListener(onTabUpdatedForPairing);

// A sleeping worker missed onUpdated; sweep the tabs already open once per
// worker start / install / startup / keepalive.
async function sweepPairingUrls() {
  let tabs = [];
  try {
    tabs = await chrome.tabs.query({});
  } catch (_e) {
    return;
  }
  for (const tab of tabs || []) {
    const candidate = (tab && (tab.url || tab.pendingUrl)) || '';
    if (!candidate) continue;
    await handlePairingUrl(tab.id, candidate).catch(function () {});
  }
}

// The offscreen document redeemed (or failed to redeem) the code. Only this
// extension's own sender is accepted; the router already checked sender.id.
async function handlePairingResult(message) {
  pairingInFlight = false;
  if (!message || message.ok !== true) return;
  const token = typeof message.token === 'string' ? message.token : '';
  if (!token) return;
  const port = Number(message.port);
  const safePort = port >= 1 && port <= 65535 ? Math.trunc(port) : CFG.defaultPort;
  const current = await getSettings();
  await chrome.storage.local.set({
    geraldSettings: Object.assign({}, current, {
      token: token,
      port: safePort,
      autoConnect: true,
    }),
  });
  // `chrome.storage.session.geraldState` (paused / evalEnabled) is never
  // touched here: auto-pair must not clear the user's kill switch.
  await ensureBridgeRunning().catch(function () {});
}

// ---------------------------------------------------------------------------
// Message router
// ---------------------------------------------------------------------------

chrome.runtime.onMessage.addListener(function (message, sender, sendResponse) {
  if (!sender || sender.id !== chrome.runtime.id) {
    sendResponse({ ok: false, error: makeError('forbidden_sender', 'unknown sender') });
    return false;
  }
  if (!message || typeof message !== 'object') {
    sendResponse({ ok: false, error: makeError('invalid_message', 'malformed message') });
    return false;
  }
  if (message.target === OFFSCREEN_TARGET) return false; // offscreen handles its own

  // A content script (content/observer.js) injected into an agent tab says hello.
  if (message.type === 'gerald:observer/ready') {
    const tabId = sender.tab && typeof sender.tab.id === 'number' ? sender.tab.id : null;
    if (tabId === null) {
      sendResponse({ ok: false, reason: 'no_tab' });
      return false;
    }
    GeraldObserverHost.onReady(tabId)
      .then(function (epoch) { sendResponse({ ok: true, epoch: epoch }); })
      .catch(function () { sendResponse({ ok: false }); });
    return true;
  }

  // The observer ran out of ref space (infinite scroll): bump the epoch.
  if (message.type === 'gerald:observer/epoch-bump') {
    const tabId = sender.tab && typeof sender.tab.id === 'number' ? sender.tab.id : null;
    if (tabId === null) {
      sendResponse({ ok: false, reason: 'no_tab' });
      return false;
    }
    GeraldObserverHost.onEpochBumpRequest(tabId)
      .then(function (epoch) { sendResponse({ ok: true, epoch: epoch }); })
      .catch(function () { sendResponse({ ok: false }); });
    return true;
  }

  // A debounced observer scan produced a fresh snapshot: cache it (and wake any
  // pending browser_observe long-poll waiter for that tab).
  if (message.type === 'gerald-obs-snap') {
    try {
      GeraldObserverHost.onSnapshotMessage(message, sender);
    } catch (_e) { /* a malformed snapshot must never kill the router */ }
    sendResponse({ ok: true });
    return false;
  }

  // Bounded reconnect/attach diagnostics from the offscreen document (event
  // names only, never a payload or the token).
  if (message.type === 'bridge_log') {
    const entries = Array.isArray(message.entries) ? message.entries : [];
    for (const entry of entries.slice(-10)) {
      if (!entry || typeof entry !== 'object') continue;
      logBridgeEvent('offscreen', entry.ev, entry.detail);
    }
    sendResponse({ ok: true });
    return false;
  }

  if (message.type === 'connection_state') {
    setState({
      connection: message.state || 'disconnected',
      bridgeVersion: message.bridgeVersion || null,
    }).catch(function () {});
    sendResponse({ ok: true });
    return false;
  }

  // The offscreen document redeemed (or rejected) a one-time pairing code.
  // This is the only place the durable token enters chrome.storage, and it is
  // merged (never written wholesale) into geraldSettings - the paused /
  // evalEnabled flags in chrome.storage.session are deliberately left alone.
  if (message.type === 'pairing_result') {
    pairingInFlight = false;
    if (message.ok !== true) {
      sendResponse({ ok: true, paired: false });
      return false;
    }
    const token = typeof message.token === 'string' ? message.token : '';
    if (!token) {
      sendResponse({
        ok: false,
        paired: false,
        error: makeError('pairing_failed', 'the bridge did not return a token'),
      });
      return false;
    }
    handlePairingResult(message)
      .then(function () { sendResponse({ ok: true, paired: true }); })
      .catch(function (err) {
        sendResponse({
          ok: false,
          paired: false,
          error: String(err && err.message ? err.message : err),
        });
      });
    return true;
  }

  // Offscreen documents expose only a subset of chrome.runtime (no storage,
  // no getManifest), so they ask us for the cached bridge config instead.
  // The token only ever travels over this runtime message path
  // (worker -> offscreen) and is never echoed in status output.
  if (message.type === 'get_bridge_config') {
    buildBridgeConfigPayload()
      .then(function (payload) {
        sendResponse(Object.assign({ ok: true }, payload));
      })
      .catch(function (err) {
        sendResponse({ ok: false, error: String(err && err.message ? err.message : err) });
      });
    return true;
  }

  if (message.type === 'ensure_offscreen') {
    // Sent by the popup's Save & connect: an explicit user request, so it may
    // connect even when `autoConnect` is false (the paused flag still wins).
    ensureOffscreenDocument()
      .then(function () { return ensureBridgeRunning({ manual: true }); })
      .then(function () { sendResponse({ ok: true }); })
      .catch(function (err) { sendResponse({ ok: false, error: String(err) }); });
    return true;
  }

  if (message.type === 'command') {
    dispatchCommand(message)
      .then(sendResponse)
      .catch(function (err) {
        sendResponse({
          ok: false,
          error: err && err.code
            ? err
            : makeError('internal_error', String(err && err.message ? err.message : err)),
        });
      });
    return true;
  }

  return false;
});

async function dispatchCommand(message) {
  const id = message.id;
  const method = String(message.method || '');
  const params = message.params && typeof message.params === 'object' ? message.params : {};

  const state = await getState();
  if (state.paused) {
    return {
      id: id,
      ok: false,
      error: makeError('paused', 'Gerald browser control is paused by the user', { sent: false }),
    };
  }
  if (CFG.allowedMethods.indexOf(method) === -1) {
    return {
      id: id,
      ok: false,
      error: makeError('unknown_method', 'unsupported method: ' + method, { sent: false }),
    };
  }
  const handler = handlers[method];
  if (!handler) {
    return {
      id: id,
      ok: false,
      error: makeError('unknown_method', 'unsupported method: ' + method, { sent: false }),
    };
  }
  const deadlineMs = clampInt(params.deadline_ms, 500, 30000, DEFAULT_DEADLINE_MS);
  try {
    const result = await withTimeout(
      Promise.resolve().then(function () { return handler(params); }),
      deadlineMs,
      'command_timeout',
      { sent: 'unknown', may_have_run: true },
    );
    return { id: id, ok: true, result: result };
  } catch (err) {
    const error = err && err.code
      ? err
      : makeError('command_failed', String(err && err.message ? err.message : err));
    return { id: id, ok: false, error: error };
  }
}

// ---------------------------------------------------------------------------
// Lifecycle: keep the bridge alive, re-adopt state after service-worker wake
// ---------------------------------------------------------------------------

// Everything the offscreen document needs. It cannot read chrome.storage and
// cannot call chrome.runtime.getManifest, so both travel in this payload.
async function buildBridgeConfigPayload() {
  const state = await getState();
  const settings = await getSettings();
  return {
    settings: {
      token: settings.token || '',
      port: Number(settings.port) || CFG.defaultPort,
      autoConnect: settings.autoConnect !== false,
    },
    paused: !!state.paused,
    extensionVersion: chrome.runtime.getManifest().version,
  };
}

// Push the current settings + paused flag + extension version to the offscreen
// document. This runtime message is the only channel that carries the pairing
// token to it. `manual` marks an explicit user request (popup Save & connect),
// which is the one path allowed to open a socket while `autoConnect` is off.
async function pushBridgeConfig(connect, manual, force) {
  const payload = await buildBridgeConfigPayload();
  await notifyOffscreen({
    type: 'bridge_config',
    settings: payload.settings,
    paused: payload.paused,
    extensionVersion: payload.extensionVersion,
    connect: connect === true,
    manual: manual === true,
    force: force === true,
  });
}

// Lifecycle entry point. Only an explicit manual request may bypass the
// `autoConnect: false` setting; the paused kill switch is never bypassed.
async function ensureBridgeRunning(options) {
  const manual = !!(options && options.manual === true);
  // `force`: the caller (keepalive alarm / startup / first message) wants a
  // HEALTHY socket, not just "an offscreen document exists". The offscreen
  // document closes any socket that is not OPEN and dials fresh.
  const force = !!(options && options.force === true);
  const state = await getState();
  const settings = await getSettings();
  if (state.paused || !settings.token) {
    // Paused kill switch or not paired yet: no socket, no reconnect.
    await pushBridgeConfig(false, manual);
    await notifyOffscreen({ type: 'disconnect' });
    return;
  }
  if (settings.autoConnect === false && !manual) {
    // Pairing is kept (token/port stay in chrome.storage.local) but the user
    // asked for no automatic connection: push the config and stay down.
    await pushBridgeConfig(false, false);
    await notifyOffscreen({ type: 'disconnect' });
    return;
  }
  await ensureOffscreenDocument();
  await ensureGroupAdopted();
  await pushBridgeConfig(true, manual, force);
  await notifyOffscreen({
    type: 'connect',
    extensionVersion: chrome.runtime.getManifest().version,
    manual: manual,
    force: force,
  });
}

// True only when the offscreen document reports an OPEN socket. Best effort:
// an unreachable offscreen document answers "not open".
async function bridgeSocketOpen() {
  try {
    const resp = await chrome.runtime.sendMessage({ target: OFFSCREEN_TARGET, type: 'status' });
    return !!(resp && resp.ok && resp.connected === true);
  } catch (_e) {
    return false;
  }
}

// Keepalive wake: guarantee the offscreen document exists AND that it is not
// sitting on a dead/half-open socket. This is the self-heal path that makes
// "the banner popped up again" impossible to strand.
async function ensureBridgeHealthy(source) {
  await ensureOffscreenDocument();
  const open = await bridgeSocketOpen();
  logBridgeEvent('sw', 'alarm_wake', source + ' open=' + (open ? '1' : '0'));
  if (!open) {
    await ensureBridgeRunning({ force: true });
  }
}

// ---------------------------------------------------------------------------
// Observer lifecycle (top-level registrations: MV3 must see listeners
// synchronously, before any await, or a sleeping worker misses the event)
// ---------------------------------------------------------------------------

// A document replacement or a SPA URL change invalidates every ref handed out
// for the previous document, so the epoch is bumped and the cache dropped.
chrome.webNavigation.onCompleted.addListener(function (details) {
  GeraldObserverHost.onNavigated(details).catch(function () {});
});
chrome.webNavigation.onHistoryStateUpdated.addListener(function (details) {
  GeraldObserverHost.onNavigated(details).catch(function () {});
});
// A closed tab frees its snapshot, its epoch and its debugger bookkeeping.
chrome.tabs.onRemoved.addListener(function (tabId) {
  try { GeraldObserverHost.onTabRemoved(tabId); } catch (_e) { /* ignore */ }
  cdpSessions.delete(tabId);
  debuggerAttached.delete(tabId);
});

chrome.runtime.onInstalled.addListener(function () {
  chrome.alarms.create('gerald-keepalive', { periodInMinutes: 0.5 });
  ensureBridgeHealthy('installed').catch(function () {});
  sweepPairingUrls().catch(function () {});
});

chrome.runtime.onStartup.addListener(function () {
  chrome.alarms.create('gerald-keepalive', { periodInMinutes: 0.5 });
  ensureBridgeHealthy('startup').catch(function () {});
  sweepPairingUrls().catch(function () {});
});

chrome.alarms.onAlarm.addListener(function (alarm) {
  if (alarm.name === 'gerald-keepalive') {
    // Guarantee the offscreen document exists AND that its socket is actually
    // OPEN: a dead or half-open socket is replaced instead of trusted.
    ensureBridgeHealthy('alarm').catch(function () {});
    // Cheap once-per-30s sweep: catches a guide tab opened while this worker
    // was asleep (and therefore missed the onUpdated event).
    sweepPairingUrls().catch(function () {});
  }
});

chrome.storage.onChanged.addListener(function (changes, area) {
  // Settings (token/port) live in storage.local; the pause flag lives in
  // storage.session. Both must reach the offscreen document, which cannot read
  // chrome.storage itself.
  if (area === 'local' && changes.geraldSettings) {
    ensureBridgeRunning().catch(function () {});
    return;
  }
  if (area === 'session' && changes.geraldState) {
    const before = changes.geraldState.oldValue || {};
    const after = changes.geraldState.newValue || {};
    if (!!before.paused !== !!after.paused) {
      ensureBridgeRunning().catch(function () {});
    }
  }
});

// Wake-on-demand: a service worker woken by an offscreen message re-reads its
// persisted state from chrome.storage.session and re-adopts the tab group.
ensureBridgeRunning().catch(function () {});
sweepPairingUrls().catch(function () {});
GeraldObserverHost.loadAgentTabs().catch(function () {});
// Restore the diagnostics ring buffer written before the last worker eviction.
chrome.storage.session.get(['geraldBridgeLog'])
  .then(function (stored) {
    const prior = stored && Array.isArray(stored.geraldBridgeLog) ? stored.geraldBridgeLog : [];
    if (prior.length === 0) return;
    const merged = prior.concat(bridgeLog).slice(-BRIDGE_LOG_MAX);
    bridgeLog = merged;
  })
  .catch(function () {});
