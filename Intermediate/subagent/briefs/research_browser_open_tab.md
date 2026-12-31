# Browser open_tab opens blank window — research

- chrome.tabs.create w/o windowId targets 'current window' = last ACTIVE window for service workers; when it isn't a normal-type window (Gerald overlay focused, all windows minimized/unfocused edge cases) it rejects 'No current window' → every call fell into the managed-mode windows.create fallback. Docs: https://developer.chrome.com/docs/extensions/reference/api/windows#the-current-window
- Consensus fix ('createTabSafe', tabrest #117 closed): resolve last-focused NORMAL window, retry with explicit windowId; windows.create only when no normal window exists. https://github.com/lamngockhuong/tabrest/issues/117
- Extra: chrome.windows.update(id,{focused:true}) after creating in existing window. https://stackoverflow.com/questions/25933556
- windowTypes filter: getLastFocused({windowTypes:['normal']}) skips popup/devtools/app windows which are the 'No current window' source.
