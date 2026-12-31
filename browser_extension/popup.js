// Gerald Browser Bridge - popup UI controller.
// Shows connection status/version/tab count, edits the bridge endpoint and
// pairing token, triggers reconnect, and exposes the pause/kill switch plus
// the opt-in browser_evaluate toggle.

'use strict';

const CFG = self.GERALD_CONFIG;

const els = {
  statusDot: document.getElementById('statusDot'),
  statusText: document.getElementById('statusText'),
  versionText: document.getElementById('versionText'),
  endpointText: document.getElementById('endpointText'),
  tabCountText: document.getElementById('tabCountText'),
  silentText: document.getElementById('silentText'),
  observedText: document.getElementById('observedText'),
  tokenInput: document.getElementById('tokenInput'),
  portInput: document.getElementById('portInput'),
  saveBtn: document.getElementById('saveBtn'),
  reconnectBtn: document.getElementById('reconnectBtn'),
  killBtn: document.getElementById('killBtn'),
  evalToggle: document.getElementById('evalToggle'),
  message: document.getElementById('message'),
};

function setMessage(text, kind) {
  els.message.textContent = text || '';
  els.message.className = kind || '';
}

function endpoint(port) {
  return 'ws://' + CFG.host + ':' + (Number(port) || CFG.defaultPort) + '/';
}

function renderStatus(state) {
  const paused = !!state.paused;
  const connection = paused ? 'paused' : (state.connection || 'disconnected');
  els.statusDot.className = connection;
  els.statusText.textContent = connection;
  els.versionText.textContent = state.extensionVersion || '-';
  els.endpointText.textContent = endpoint(state.port);
  els.tabCountText.textContent = state.openTabs == null ? '-' : String(state.openTabs);
  // One-line silent browsing indicator. Silent mode itself is decided by the
  // Gerald daemon per command (params.silent); what we can show here is whether
  // a dedicated minimized silent window is currently alive in this browser.
  if (els.silentText) {
    const silentId = state.silentWindowId;
    els.silentText.textContent = (typeof silentId === 'number' && silentId >= 0)
      ? 'on (minimized window #' + silentId + ')'
      : 'off';
  }
  // Realtime observation: tabs the agent touched that currently have a live
  // element snapshot cached in the service worker.
  if (els.observedText) {
    const observed = state.observedTabs;
    els.observedText.textContent = observed == null ? '-' : String(observed);
  }
  els.killBtn.textContent = paused ? 'Resume control' : 'Pause control';
}

async function readSession() {
  const stored = await chrome.storage.session.get(['geraldState']);
  return stored.geraldState || {};
}

async function readLocal() {
  const stored = await chrome.storage.local.get(['geraldSettings']);
  return Object.assign({ token: '', port: CFG.defaultPort, autoConnect: true }, stored.geraldSettings || {});
}

async function writeState(patch) {
  const current = await readSession();
  const next = Object.assign({}, current, patch);
  await chrome.storage.session.set({ geraldState: next });
  return next;
}

async function refresh(options) {
  const quiet = !!(options && options.quiet === true);
  const local = await readLocal();
  const state = await readSession();

  // Tab count comes from the worker (it owns tab APIs).
  let openTabs = null;
  let observedTabs = null;
  try {
    const resp = await chrome.runtime.sendMessage({ type: 'command', id: 'popup', method: 'status', params: {} });
    if (resp && resp.ok && resp.result) {
      openTabs = resp.result.open_tabs;
      observedTabs = resp.result.observed_tabs;
    }
  } catch (_e) {
    // worker asleep; leave unknown
  }

  // Never overwrite a field the user is editing (or a token they just typed)
  // during a background refresh; the token value itself is never rendered as
  // text anywhere, only into the password input.
  if (!quiet || document.activeElement !== els.tokenInput) {
    els.tokenInput.value = local.token || '';
  }
  if (!quiet || document.activeElement !== els.portInput) {
    els.portInput.value = String(local.port || CFG.defaultPort);
  }
  els.evalToggle.checked = !!state.evalEnabled;

  renderStatus({
    paused: !!state.paused,
    connection: state.connection || 'disconnected',
    extensionVersion: chrome.runtime.getManifest().version,
    port: local.port || CFG.defaultPort,
    openTabs: openTabs,
    observedTabs: observedTabs,
    silentWindowId: state.silentWindowId,
  });
  return { local: local, state: state };
}

// A token that appears in storage without the popup's own Save & connect is
// the automatic pairing path having succeeded. Announce the *fact* only - the
// token and the one-time code are never displayed.
chrome.storage.onChanged.addListener(function (changes, area) {
  if (area !== 'local' || !changes.geraldSettings) return;
  const next = changes.geraldSettings.newValue || {};
  const prev = changes.geraldSettings.oldValue || {};
  const hadToken = typeof prev.token === 'string' && prev.token.length > 0;
  const hasToken = typeof next.token === 'string' && next.token.length > 0;
  if (hasToken && !hadToken) {
    setMessage('Paired automatically. Connecting to ' + endpoint(next.port), 'ok');
  }
  refresh({ quiet: true }).catch(function () {});
});

// Keep the popup live while it is open so it visibly turns `connected` after
// an automatic pairing (the worker owns the connection state).
setInterval(function () {
  refresh({ quiet: true }).catch(function () {});
}, 2000);

els.saveBtn.addEventListener('click', async function () {
  const token = els.tokenInput.value.trim();
  const port = Math.max(1, Math.min(65535, Number(els.portInput.value) || CFG.defaultPort));
  if (!token) {
    setMessage(
      'Nothing to save yet. Let Gerald open its setup guide to pair automatically, '
      + 'or paste the token from the Gerald daemon as a manual fallback.',
      'error',
    );
    return;
  }
  const current = await readLocal();
  await chrome.storage.local.set({
    geraldSettings: Object.assign({}, current, { token: token, port: port }),
  });
  await writeState({ paused: false });
  // Re-creating/resuming the offscreen bridge is owned by background.js.
  try {
    await chrome.runtime.sendMessage({ type: 'ensure_offscreen' });
  } catch (_e) {
    // background wakes on the storage change
  }
  setMessage('Saved. Connecting to ' + endpoint(port), 'ok');
  await refresh();
});

els.reconnectBtn.addEventListener('click', async function () {
  await writeState({ paused: false });
  try {
    await chrome.runtime.sendMessage({ target: 'gerald-offscreen', type: 'reconnect' });
    setMessage('Reconnect requested.', 'ok');
  } catch (_e) {
    setMessage('Reconnect requested; the bridge will retry.', 'ok');
  }
  await refresh();
});

els.killBtn.addEventListener('click', async function () {
  const state = await readSession();
  const paused = !state.paused;
  await writeState({ paused: paused });
  try {
    if (paused) {
      await chrome.runtime.sendMessage({ target: 'gerald-offscreen', type: 'disconnect' });
    } else {
      await chrome.runtime.sendMessage({ target: 'gerald-offscreen', type: 'reconnect' });
    }
  } catch (_e) {
    // worker/offscreen will observe the state change
  }
  setMessage(paused ? 'Paused: Gerald can no longer drive the browser.' : 'Resumed.', paused ? 'error' : 'ok');
  await refresh();
});

els.evalToggle.addEventListener('change', async function () {
  await writeState({ evalEnabled: els.evalToggle.checked });
  setMessage(
    els.evalToggle.checked
      ? 'browser_evaluate is now allowed (still requires approval on the Gerald side).'
      : 'browser_evaluate is disabled.',
    els.evalToggle.checked ? 'error' : 'ok',
  );
});

refresh().catch(function (err) {
  setMessage(String(err && err.message ? err.message : err), 'error');
});
