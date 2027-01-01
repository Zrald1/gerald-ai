---
name: browser-interaction
description: How to click and type reliably in the browser — the trust escalation ladder and when to climb it
---

# Browser interaction procedure

Use this whenever clicking or typing in the user's browser, especially on
sophisticated web apps (Gemini, ChatGPT, Google Docs, banking sites).

## Clicking — climb the ladder, stop when it works

1. Start with `browser_click` using the `ref` from a fresh `browser_observe`.
   Refs are exact; never guess x/y coordinates when a ref exists.
2. If the result reports `possibly_ignored: true` or the control visibly does
   not react (re-observe and compare), escalate to `trusted: true`. This uses
   the debugger — Chrome shows a temporary infobar, that is normal.
3. If trusted input is unsuitable or also fails, escalate to
   `real_mouse: true`. This moves the user's real cursor to the element's
   measured screen position — indistinguishable from the user's own hand, no
   site can ignore it. Requirements: the browser window must be visible and
   unobstructed; honest errors (`browser_window_not_found`,
   `ambiguous_browser_window`, `target_obstructed`) mean nothing was clicked —
   bring the browser forward and retry, do not retry blindly.

## Typing

1. `browser_type_text` with the element ref; use `clear: true` when replacing
   existing content.
2. Same escalation: untrusted keystrokes can be ignored by rich editors —
   retry with `trusted: true` when the text did not land.

## Pitfalls that cost real time

- Refs go stale after navigation or DOM re-renders: `stale_ref` means
  re-observe, never retry the same ref.
- After clicking submit/send controls, verify the effect (re-observe or read
  the result) before reporting success — a click that dispatched is not a
  click that landed.
- If `browser_observe` shows the element but clicks keep missing, check for
  overlays or cookie banners covering the target — dismiss them first.
