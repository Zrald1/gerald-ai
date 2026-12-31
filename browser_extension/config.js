// Shared config for all Gerald browser bridge scripts.
// Plain ES2020 classic script; loaded before background.js via importScripts,
// and before offscreen.js / popup.js via <script src>.

(function (global) {
  'use strict';
  global.GERALD_CONFIG = Object.freeze({
    bridgeVersion: 1,
    host: '127.0.0.1',
    defaultPort: 43839,
    // Fast reconnect + ping-pong deadline (see README "Self-healing bridge").
    // 250 ms first retry, capped at 4 s, with jitter applied by offscreen.js.
    reconnectBaseMs: 250,
    reconnectMaxMs: 4000,
    pingIntervalMs: 3000,
    // A ping that is not answered within this window means the socket is a
    // zombie (daemon restarted, laptop slept): close it and dial fresh.
    pongDeadlineMs: 5000,
    defaultDeadlineMs: 20000,
    limits: Object.freeze({
      maxTextChars: 20000,
      maxHtmlChars: 30000,
      maxSnapshotNodes: 400,
      maxElements: 100,
      maxLogEntries: 100,
      maxScreenshotBytes: 8388608,
    }),
    allowedMethods: Object.freeze([
      'status',
      'list_tabs',
      'get_active_tab',
      'get_page_text',
      'get_page_html',
      'get_page_snapshot',
      'find_elements',
      'screenshot',
      'read_console',
      'read_network',
      'wait_for',
      'observe',
      'open_tab',
      'navigate',
      'search',
      'switch_tab',
      'close_tab',
      'go_back',
      'go_forward',
      'reload',
      'scroll',
      'click',
      'type_text',
      'press_key',
      'evaluate',
      // Window / workspace control for Gerald's own browser window.
      'list_windows',
      'get_window',
      'tab_metrics',
      'window_update',
      'window_create',
      'window_close',
      'detach_tabs',
      'move_tab',
      'focus_window',
      'restore_windows',
      'workspace_arrange',
    ]),
  });
})(typeof self !== 'undefined' ? self : this);
