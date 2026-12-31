// Gerald Browser Bridge - offscreen document WebSocket client.
//
// Owns the single loopback connection to the Gerald Python MCP daemon bridge
// at ws://127.0.0.1:<port> (default 43839). First frame is always the hello
// handshake. Inbound {id, method, params} commands are forwarded to the
// service worker and answered with {id, ok, result|error} within a deadline.
//
// NOTE: offscreen documents get only a narrow slice of chrome.runtime (id,
// getURL, sendMessage, onMessage, connect - no getManifest) and no
// chrome.storage at all. So settings, the paused flag and the extension
// version all arrive as runtime messages from background.js: on boot we send
// get_bridge_config, and the worker pushes bridge_config / connect updates
// when they change. Never call chrome.storage or getManifest from this file.
//
// Attribution: the offscreen-document-as-WebSocket-owner shape is adapted
// from agent360dev/browser-mcp (MIT). Gerald connects to one explicit port
// instead of scanning a range, and never retries a command on its own.

'use strict';

const CFG = self.GERALD_CONFIG;

const DEFAULT_SETTINGS = { token: '', port: CFG.defaultPort, autoConnect: true };

// Offscreen documents only get chrome.runtime - chrome.storage and
// chrome.runtime.getManifest are NOT available here. The service worker owns
// all storage and the manifest, and hands us a cached copy through runtime
// messages (get_bridge_config / bridge_config).
let currentSettings = Object.assign({}, DEFAULT_SETTINGS);
let currentPaused = false;
let currentExtensionVersion = 'unknown';
let configLoaded = false;

let socket = null;
let pendingSocket = null; // constructed but not yet open
let connectDesired = false;
let connecting = false;
let reconnectAttempt = 0;
let reconnectTimer = null;
let pingTimer = null;
let lastError = '';
let lastConnectedAt = 0;
// Timestamp of the last inbound frame of any kind. The ping loop uses it to
// detect a zombie socket (daemon restarted, laptop slept): if a ping goes out
// and nothing comes back within CFG.pongDeadlineMs, the socket is closed and
// re-dialled instead of being trusted forever.
let lastInboundAt = 0;
let pingSinceAt = 0;

// Ids of commands received on the socket that are still unresolved.
const inflight = new Set();

// One-shot pairing exchange: a *separate* short-lived socket that redeems a
// single-use pairing code for the durable bridge token. It is deliberately
// independent of `socket`/`pendingSocket`/`connectDesired` so it can never be
// touched by the reconnect/backoff machinery or mistaken for the bridge
// session.
const PAIR_TIMEOUT_MS = 10000;
let pairSocket = null;
let pairTimer = null;
let pairing = false;

// Sockets we abandoned on purpose (disconnect/reconnect/settings change).
// Their late close/error/message events must never drive state again.
const abandonedSockets = new WeakSet();

// Bounded diagnostics ring buffer: EVENT NAMES ONLY, never a payload, never the
// token, never a URL. background.js keeps its own copy in
// chrome.storage.session.geraldBridgeLog (this document has no chrome.storage).
const LOG_MAX = 60;
const bridgeLog = [];

function logEvent(ev, detail) {
  try {
    bridgeLog.push({
      t: Date.now(),
      src: 'offscreen',
      ev: String(ev || ''),
      detail: detail === undefined || detail === null ? null : String(detail).slice(0, 80),
    });
    while (bridgeLog.length > LOG_MAX) bridgeLog.shift();
    chrome.runtime.sendMessage({ type: 'bridge_log', entries: bridgeLog.slice(-10) })
      .catch(function () { /* worker asleep: the entry stays local */ });
  } catch (_e) {
    // logging must never break the socket loop
  }
}

function readyStateName(ws) {
  if (!ws) return 'none';
  switch (ws.readyState) {
    case 0: return 'CONNECTING';
    case 1: return 'OPEN';
    case 2: return 'CLOSING';
    case 3: return 'CLOSED';
    default: return String(ws.readyState);
  }
}

// ---------------------------------------------------------------------------
// Cached config (owned by the service worker; delivered over runtime messages)
// ---------------------------------------------------------------------------

function normalizeSettings(raw) {
  const src = raw && typeof raw === 'object' ? raw : {};
  return {
    token: typeof src.token === 'string' ? src.token : '',
    port: Number(src.port) || CFG.defaultPort,
    autoConnect: src.autoConnect !== false,
  };
}

// Cache settings/paused/extensionVersion from any worker message. Returns true
// when something that affects the socket actually changed (token or port).
function cacheConfig(settings, paused, extensionVersion) {
  let changed = false;
  if (settings !== undefined && settings !== null && typeof settings === 'object') {
    const next = normalizeSettings(settings);
    const nextKey = next.token + '|' + next.port;
    const prevKey = currentSettings.token + '|' + currentSettings.port;
    if (configLoaded && nextKey !== prevKey) changed = true;
    currentSettings = next;
    configLoaded = true;
  }
  if (paused !== undefined && paused !== null) {
    currentPaused = paused === true;
  }
  if (typeof extensionVersion === 'string' && extensionVersion) {
    currentExtensionVersion = extensionVersion;
  }
  return changed;
}

async function fetchBridgeConfig() {
  try {
    const resp = await chrome.runtime.sendMessage({ type: 'get_bridge_config' });
    if (resp && resp.ok) {
      cacheConfig(resp.settings, resp.paused, resp.extensionVersion);
      return true;
    }
  } catch (_e) {
    // worker asleep/unreachable; keep whatever we have cached
  }
  return false;
}

async function reportState(state, bridgeVersion) {
  try {
    await chrome.runtime.sendMessage({
      type: 'connection_state',
      state: state,
      bridgeVersion: bridgeVersion || null,
    });
  } catch (_e) {
    // service worker may be waking up; state is tracked locally too
  }
}

// ---------------------------------------------------------------------------
// Connection management
// ---------------------------------------------------------------------------

function clearTimers() {
  if (reconnectTimer) {
    clearTimeout(reconnectTimer);
    reconnectTimer = null;
  }
  if (pingTimer) {
    clearInterval(pingTimer);
    pingTimer = null;
  }
}

// `autoConnect: false` suppresses every *automatic* socket open and reconnect:
// the saved token/port stay in chrome.storage.local (pairing is kept), but no
// socket is opened on boot, on a config push or on a retry timer. An explicit
// user action from the popup (Save & connect / Reconnect) still connects, so
// the flag never dead-ends the manual pairing path.
function autoConnectAllowed() {
  return currentSettings.autoConnect !== false;
}

function scheduleReconnect(reason) {
  clearTimers();
  lastError = reason || lastError;
  reportState('disconnected', null);
  if (!connectDesired) return;
  if (!autoConnectAllowed()) {
    // No automatic retries while auto-connect is turned off.
    connectDesired = false;
    reconnectAttempt = 0;
    return;
  }
  const base = Math.min(
    CFG.reconnectMaxMs,
    CFG.reconnectBaseMs * Math.pow(2, Math.min(reconnectAttempt, 6)),
  );
  // Jitter (up to +25%) so two clients that lost the daemon together do not
  // re-dial in lockstep.
  const delay = Math.round(base + (base * 0.25 * Math.random()));
  reconnectAttempt += 1;
  logEvent('reconnect_scheduled', delay);
  if (!reconnectTimer) {
    reconnectTimer = setTimeout(function () {
      reconnectTimer = null;
      openSocket();
    }, delay);
  }
}

// `manual` is true only for an explicit popup/user request; everything else
// (boot, retry timer, config push) is automatic and gated by autoConnect.
async function openSocket(manual) {
  // Never early-return just because a `ws` object exists: a socket that is not
  // OPEN cannot be trusted (CONNECTING can hang for minutes, and a half-open
  // socket looks alive). Abandon it and dial fresh.
  if (socket && socket.readyState !== WebSocket.OPEN) {
    abandonedSockets.add(socket);
    try { socket.close(); } catch (_e) { /* ignore */ }
    socket = null;
  }
  if (pendingSocket) {
    abandonedSockets.add(pendingSocket);
    try { pendingSocket.close(); } catch (_e) { /* ignore */ }
    pendingSocket = null;
  }
  connecting = false;
  logEvent('ws_dial', 'attempt=' + reconnectAttempt);
  if (manual !== true && !autoConnectAllowed()) {
    connectDesired = false;
    reconnectAttempt = 0;
    reportState('disconnected', null);
    return;
  }
  connecting = true;
  try {
    if (!configLoaded) await fetchBridgeConfig();
    if (currentPaused) {
      connecting = false;
      connectDesired = false;
      return;
    }
    const settings = currentSettings;
    if (!settings.token) {
      connecting = false;
      lastError = 'no pairing token saved';
      reportState('disconnected', null);
      return;
    }
    const port = Number(settings.port) || CFG.defaultPort;
    const url = 'ws://' + CFG.host + ':' + port + '/';
    reportState('connecting', null);

    let ws;
    try {
      ws = new WebSocket(url);
    } catch (err) {
      connecting = false;
      scheduleReconnect(String(err && err.message ? err.message : err));
      return;
    }
    pendingSocket = ws;
    attachHandlers(ws, settings);
  } catch (err) {
    connecting = false;
    scheduleReconnect(String(err && err.message ? err.message : err));
  }
}

function attachHandlers(ws, settings) {
  const stale = function () { return abandonedSockets.has(ws); };

  ws.onopen = function () {
    if (stale()) {
      try { ws.close(); } catch (_e) { /* ignore */ }
      return;
    }
    connecting = false;
    if (pendingSocket === ws) pendingSocket = null;
    reconnectAttempt = 0;
    lastConnectedAt = Date.now();
    lastInboundAt = Date.now();
    pingSinceAt = 0;
    socket = ws;
    logEvent('ws_open', null);
    try {
      ws.send(JSON.stringify({
        type: 'hello',
        token: settings.token,
        extensionVersion: currentExtensionVersion,
        browser: /Edg\//.test(navigator.userAgent) ? 'edge' : 'chrome',
        capabilities: CFG.allowedMethods.slice(),
        bridgeVersion: CFG.bridgeVersion,
      }));
    } catch (err) {
      lastError = String(err && err.message ? err.message : err);
      try { ws.close(); } catch (_e) { /* ignore */ }
      return;
    }
    reportState('connected', CFG.bridgeVersion);
    if (pingTimer) clearInterval(pingTimer);
    pingTimer = setInterval(function () {
      if (!socket || socket.readyState !== WebSocket.OPEN) return;
      const deadlineMs = Number(CFG.pongDeadlineMs) || 5000;
      // Zombie detection: a previous ping went unanswered past the deadline.
      if (pingSinceAt && (Date.now() - pingSinceAt) > deadlineMs &&
          Date.now() - lastInboundAt > deadlineMs) {
        logEvent('ping_timeout', 'no inbound for ' + (Date.now() - lastInboundAt) + 'ms');
        pingSinceAt = 0;
        const dead = socket;
        socket = null;
        abandonedSockets.add(dead);
        try { dead.close(); } catch (_e) { /* ignore */ }
        clearTimers();
        scheduleReconnect('bridge ping timed out');
        return;
      }
      pingSinceAt = Date.now();
      try {
        socket.send(JSON.stringify({ type: 'ping', ts: Date.now() }));
        logEvent('ping_sent', null);
      } catch (_e) {
        // the close handler reconnects
      }
    }, Number(CFG.pingIntervalMs) || 3000);
  };

  ws.onmessage = function (event) {
    if (stale()) return;
    lastInboundAt = Date.now();
    pingSinceAt = 0;
    let msg;
    try {
      msg = JSON.parse(String(event.data));
    } catch (_e) {
      return; // ignore malformed frames
    }
    if (!msg || typeof msg !== 'object') return;
    // The Gerald bridge answers a durable-token hello with `hello_ok`;
    // `hello_ack`/`welcome` are kept for compatibility with older daemons.
    if (msg.type === 'hello_ok' || msg.type === 'hello_ack' || msg.type === 'welcome') {
      reportState('connected', msg.bridgeVersion || CFG.bridgeVersion);
      return;
    }
    if (msg.type === 'pong') {
      logEvent('pong_ok', null);
      return;
    }
    if (typeof msg.method === 'string' && msg.id !== undefined) {
      handleCommand(msg).catch(function (err) {
        sendResult(msg.id, false, null, {
          code: 'internal_error',
          message: String(err && err.message ? err.message : err),
        });
      });
    }
  };

  ws.onerror = function () {
    if (stale()) return;
    lastError = 'socket error';
    logEvent('ws_error', readyStateName(ws));
  };

  ws.onclose = function () {
    if (stale()) return; // we abandoned this socket on purpose
    logEvent('ws_close', 'code=' + (ws && typeof ws.readyState === 'number' ? ws.readyState : 'na'));
    if (socket === ws) socket = null;
    if (pendingSocket === ws) pendingSocket = null;
    if (connecting) connecting = false;
    clearTimers();
    // Commands still in flight are unresolved: answer them honestly so the
    // daemon is never left waiting and never silently retries a side effect.
    for (const id of Array.from(inflight)) {
      inflight.delete(id);
      sendResult(id, false, null, {
        code: 'bridge_disconnected',
        message: 'bridge connection closed before the command answered',
        sent: 'unknown',
        may_have_run: true,
      });
    }
    scheduleReconnect(lastError || 'connection closed');
  };
}

function disconnect(reason) {
  connectDesired = false;
  connecting = false;
  clearTimers();
  reconnectAttempt = 0;
  // Any pause/disconnect also abandons an in-flight pairing exchange: the code
  // is single-use and the user asked for no socket.
  cleanupPairSocket();
  pairing = false;
  // Answer anything still in flight before dropping the channel.
  for (const id of Array.from(inflight)) {
    inflight.delete(id);
    sendResult(id, false, null, {
      code: 'bridge_disconnected',
      message: 'bridge disconnected before the command answered',
      sent: 'unknown',
      may_have_run: true,
    });
  }
  const sockets = [socket, pendingSocket];
  for (const ws of sockets) {
    if (!ws) continue;
    abandonedSockets.add(ws); // its late close/error events must be ignored
    try { ws.close(); } catch (_e) { /* ignore */ }
  }
  socket = null;
  pendingSocket = null;
  lastError = reason || 'disconnected';
  reportState('disconnected', null);
}

// `force` (sent by the worker's keepalive alarm / startup wake) drops a socket
// that is not OPEN and re-dials immediately instead of trusting it.
function requestConnect(manual, force) {
  if (manual !== true && !autoConnectAllowed()) {
    connectDesired = false;
    reconnectAttempt = 0;
    clearTimers();
    reportState('disconnected', null);
    return;
  }
  connectDesired = true;
  reconnectAttempt = 0;
  clearTimers();
  const healthy = !!(socket && socket.readyState === WebSocket.OPEN);
  if (force === true && !healthy) {
    if (socket) {
      abandonedSockets.add(socket);
      try { socket.close(); } catch (_e) { /* ignore */ }
      socket = null;
    }
    if (pendingSocket) {
      abandonedSockets.add(pendingSocket);
      try { pendingSocket.close(); } catch (_e) { /* ignore */ }
      pendingSocket = null;
    }
    connecting = false;
    logEvent('force_redial', null);
    openSocket(manual === true);
    return;
  }
  if (!healthy && !connecting) openSocket(manual === true);
}

// ---------------------------------------------------------------------------
// One-shot pairing (single-use code -> durable token)
// ---------------------------------------------------------------------------
//
// The service worker sends {type:'pair', pairingCode, port} after it observed
// Gerald's local setup guide URL. We open a throwaway socket to the bridge,
// send a `hello` carrying `pairingCode` instead of `token`, and the bridge
// answers `{type:'hello_ok', token: <durable token>, ...}` exactly once. The
// token then goes straight back to the worker (the only component allowed to
// touch chrome.storage) and the socket is discarded.
//
// Security notes encoded here: neither the code nor the returned token is ever
// logged or written to storage from this file; this socket never drives
// connection state/reportState, so a pairing failure cannot corrupt (or open)
// the real bridge session; and while paused we refuse to open it at all.

function isPairingCodeShape(code) {
  return typeof code === 'string' && /^[0-9a-fA-F]{16,128}$/.test(code);
}

function cleanupPairSocket() {
  if (pairTimer) {
    clearTimeout(pairTimer);
    pairTimer = null;
  }
  const ws = pairSocket;
  pairSocket = null;
  if (ws) {
    abandonedSockets.add(ws);
    try { ws.close(); } catch (_e) { /* ignore */ }
  }
}

async function sendPairingResult(ok, token, port) {
  const frame = ok
    ? { type: 'pairing_result', ok: true, token: token, port: port }
    : { type: 'pairing_result', ok: false, error: { code: 'pairing_failed', message: 'pairing code was not accepted' } };
  try {
    await chrome.runtime.sendMessage(frame);
  } catch (_e) {
    // worker asleep/unreachable: the one-shot code will have expired by the
    // time it wakes, and the user can reopen the setup guide.
  }
}

function pairWithCode(code, port) {
  if (pairing) return false;
  if (currentPaused) return false;
  if (!isPairingCodeShape(code)) return false;
  const bridgePort = Number(port) || Number(currentSettings.port) || CFG.defaultPort;
  if (!(bridgePort >= 1 && bridgePort <= 65535)) return false;

  pairing = true;
  let settled = false;
  const finish = function (ok, token) {
    if (settled) return;
    settled = true;
    pairing = false;
    cleanupPairSocket();
    sendPairingResult(ok === true, ok === true ? token : '', bridgePort);
  };

  let ws;
  try {
    ws = new WebSocket('ws://' + CFG.host + ':' + bridgePort + '/');
  } catch (_e) {
    finish(false);
    return false;
  }
  pairSocket = ws;
  pairTimer = setTimeout(function () {
    pairTimer = null;
    finish(false);
  }, PAIR_TIMEOUT_MS);

  ws.onopen = function () {
    if (pairSocket !== ws || settled) return;
    try {
      ws.send(JSON.stringify({
        type: 'hello',
        pairingCode: code,
        extensionVersion: currentExtensionVersion,
        browser: /Edg\//.test(navigator.userAgent) ? 'edge' : 'chrome',
        capabilities: CFG.allowedMethods.slice(),
        bridgeVersion: CFG.bridgeVersion,
      }));
    } catch (_e) {
      finish(false);
    }
  };

  ws.onmessage = function (event) {
    if (pairSocket !== ws || settled) return;
    let msg;
    try {
      msg = JSON.parse(String(event.data));
    } catch (_e) {
      return;
    }
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'hello_ok' || msg.type === 'hello_ack' || msg.type === 'welcome') {
      const token = typeof msg.token === 'string' ? msg.token : '';
      if (token) finish(true, token);
      else finish(false);
      return;
    }
    if (msg.type === 'hello_error' || msg.type === 'error') finish(false);
  };

  ws.onerror = function () {
    finish(false);
  };

  ws.onclose = function () {
    if (pairSocket !== ws) return;
    finish(false);
  };

  return true;
}

// ---------------------------------------------------------------------------
// Command dispatch to the service worker
// ---------------------------------------------------------------------------

function sendResult(id, ok, result, error) {
  if (!socket || socket.readyState !== WebSocket.OPEN) return;
  const frame = { id: id, ok: ok };
  if (ok) frame.result = result === undefined ? null : result;
  else frame.error = error || { code: 'command_failed', message: 'failed' };
  try {
    socket.send(JSON.stringify(frame));
  } catch (_e) {
    // socket closed; onclose handles state
  }
}

async function handleCommand(msg) {
  const id = msg.id;
  const method = String(msg.method || '');
  const params = msg.params && typeof msg.params === 'object' ? msg.params : {};

  if (CFG.allowedMethods.indexOf(method) === -1) {
    sendResult(id, false, null, {
      code: 'unknown_method',
      message: 'unsupported method: ' + method,
      sent: false,
    });
    return;
  }

  // Per-command bounded deadline (the worker enforces its own too).
  const deadline = Math.max(1000, Math.min(30000, Number(params.deadline_ms) || CFG.defaultDeadlineMs));
  inflight.add(id);

  let settled = false;
  const timer = setTimeout(function () {
    if (settled) return;
    settled = true;
    inflight.delete(id);
    sendResult(id, false, null, {
      code: 'bridge_timeout',
      message: 'command did not answer within ' + deadline + ' ms',
      sent: 'unknown',
      may_have_run: true,
    });
  }, deadline + 500);

  try {
    const resp = await chrome.runtime.sendMessage({
      type: 'command',
      id: id,
      method: method,
      params: params,
    });
    if (settled) return;
    settled = true;
    clearTimeout(timer);
    inflight.delete(id);
    if (resp && resp.ok) {
      sendResult(id, true, resp.result, null);
    } else {
      sendResult(id, false, null, (resp && resp.error) || {
        code: 'command_failed',
        message: 'no response from the service worker',
      });
    }
  } catch (err) {
    if (settled) return;
    settled = true;
    clearTimeout(timer);
    inflight.delete(id);
    sendResult(id, false, null, {
      code: 'worker_unreachable',
      message: String(err && err.message ? err.message : err),
      sent: 'unknown',
      may_have_run: true,
    });
  }
}

// ---------------------------------------------------------------------------
// Control messages from the service worker / popup
// ---------------------------------------------------------------------------

chrome.runtime.onMessage.addListener(function (message, sender, sendResponse) {
  if (!sender || sender.id !== chrome.runtime.id) return false;
  if (!message || typeof message !== 'object') return false;
  if (message.target !== 'gerald-offscreen') return false;

  if (message.type === 'bridge_config') {
    // Config push from the service worker (settings/paused/version changed).
    const changed = cacheConfig(message.settings, message.paused, message.extensionVersion);
    if (currentPaused) {
      disconnect('paused by the user');
      sendResponse({ ok: true, paused: true, state: 'disconnected' });
      return false;
    }
    const manual = message.manual === true;
    if (!manual && !autoConnectAllowed()) {
      // autoConnect is off: keep the settings cached but never open a socket
      // on our own. A changed token/port still drops the now-stale socket; an
      // unchanged config is left alone so an explicitly requested manual
      // connection (popup Save & connect) is not torn down by a later push.
      if (changed) disconnect('settings changed (auto-connect is off)');
      sendResponse({
        ok: true,
        autoConnect: false,
        state: socket ? 'connected' : (connecting ? 'connecting' : 'disconnected'),
      });
      return false;
    }
    if (changed) {
      disconnect('settings changed');
      connectDesired = true;
      reconnectAttempt = 0;
      openSocket(manual);
    } else if (message.connect === true) {
      // The worker explicitly asked for a connection (resume, fresh pair, or a
      // keepalive wake that found no OPEN socket).
      if (currentSettings.token) requestConnect(manual, message.force === true);
    }
    sendResponse({ ok: true, state: socket ? 'connected' : (connecting ? 'connecting' : 'disconnected') });
    return false;
  }

  if (message.type === 'connect') {
    if (message.settings !== undefined || message.paused !== undefined || message.extensionVersion !== undefined) {
      cacheConfig(message.settings, message.paused, message.extensionVersion);
    }
    if (currentPaused) {
      disconnect('paused by the user');
      sendResponse({ ok: true, paused: true, state: 'disconnected' });
      return false;
    }
    if (!currentSettings.token) {
      sendResponse({ ok: true, state: 'disconnected', reason: 'no token' });
      return false;
    }
    if (message.manual !== true && !autoConnectAllowed()) {
      sendResponse({ ok: true, state: 'disconnected', reason: 'auto_connect_off' });
      return false;
    }
    requestConnect(message.manual === true, message.force === true);
    sendResponse({ ok: true, state: socket ? 'connected' : (connecting ? 'connecting' : 'disconnected') });
    return false;
  }

  if (message.type === 'pair') {
    // One-shot pairing-code redemption requested by the service worker after
    // it spotted Gerald's local setup guide URL. The paused kill switch wins:
    // no socket, no settings write.
    if (currentPaused) {
      sendResponse({ ok: true, paused: true, started: false });
      return false;
    }
    const started = pairWithCode(message.pairingCode, message.port);
    sendResponse({ ok: true, started: started });
    return false;
  }

  if (message.type === 'disconnect') {
    // A pause/disconnect must also abandon an in-flight pairing exchange: the
    // code is single-use and the user asked for no socket.
    cleanupPairSocket();
    pairing = false;
    disconnect('paused or disconnected by user');
    sendResponse({ ok: true });
    return false;
  }

  if (message.type === 'reconnect') {
    // Always an explicit user action (popup Reconnect): it may connect even
    // when autoConnect is off, but it never overrides the paused kill switch.
    connectDesired = false;
    disconnect('reconnect requested');
    // Ask the worker for fresh config before reconnecting.
    fetchBridgeConfig().then(function () {
      if (currentPaused || !currentSettings.token) return;
      requestConnect(true);
    });
    sendResponse({ ok: true });
    return false;
  }

  if (message.type === 'status') {
    sendResponse({
      ok: true,
      connected: !!(socket && socket.readyState === WebSocket.OPEN),
      connecting: connecting,
      paused: currentPaused,
      autoConnect: autoConnectAllowed(),
      lastError: lastError,
      lastConnectedAt: lastConnectedAt,
      inFlight: inflight.size,
      socketState: readyStateName(socket || pendingSocket),
      lastInboundAt: lastInboundAt,
      log: bridgeLog.slice(-20),
    });
    return false;
  }
  return false;
});

// Startup: the offscreen document cannot read chrome.storage, so it asks the
// service worker for the cached config and only then connects. Booting is an
// automatic connect, so `autoConnect: false` keeps the socket closed here;
// the popup's Save & connect / Reconnect still sends an explicit manual
// message. The paused kill switch always wins.
(async function boot() {
  await fetchBridgeConfig();
  if (currentPaused || !currentSettings.token) {
    reportState('disconnected', null);
    return;
  }
  if (!autoConnectAllowed()) {
    reportState('disconnected', null);
    return;
  }
  connectDesired = true;
  requestConnect();
})();
