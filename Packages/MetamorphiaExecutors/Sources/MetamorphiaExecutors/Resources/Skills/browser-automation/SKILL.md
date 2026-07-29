---
name: browser-automation
description: Open URLs, read tab state, and drive Google Chrome via AppleScript. Use when the user says "open this in my browser", "what tab am I on", "close all YouTube tabs".
---

# Browser Automation

**Google Chrome is this user's browser. Never open or drive Safari** — not
for opening a URL, not for reading a tab, not as a fallback. Chrome is also
the only family where DOM reads and click/type dispatch work properly.

For multi-step web tasks (forms, logins, navigation chains) prefer the
`mcp__browseruse__browser_*` tools over AppleScript.

## Open a URL

Use the `open_url` tool (it targets Chrome), or explicitly:
```bash
open -a "Google Chrome" "https://example.com"
```

## Read current tab

Chrome:
```applescript
tell application "Google Chrome"
  return {URL of active tab of window 1, title of active tab of window 1}
end tell
```

## List every open tab

Chrome uses `tabs of window` with `URL` and `title`.

## Close tabs matching a pattern

## Run JavaScript in a tab (Chrome only)

```applescript
tell application "Google Chrome"
  execute active tab of window 1 javascript "document.title"
end tell
```


## Reload / back / forward

- Chrome: `tell application "Google Chrome" to reload active tab of window 1`

## Gotchas

- First run prompts for Automation access to the browser (`-1743` on denial).
- Chrome's `execute ... javascript` returns a string (or AppleScript-native types for primitives). Complex objects come back as `missing value` — serialize to JSON in the JS side.
- For real scraping, `fetch_url_content` is faster and doesn't depend on a running browser.
