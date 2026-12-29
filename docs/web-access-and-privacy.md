# Privacy-First Web Access & Browser Control

**ZCode Native** is designed so AI agents can search the web and read pages **without peeking at your browsing history, open tabs, email, or signed-in sessions** — and without bundling Chromium (~240 MB+).

By default, the **Browser Door is closed**. Nothing listens on a local port, no background extension watches what you browse, and no Brave/Chrome/Safari security settings are ever modified behind your back.

![The Browser Door: Closed by Default](assets/browser-privacy-door.png)

---

## Why This Matters (What's at Stake)

Your everyday web browser holds your most sensitive state: email, banking, private docs, internal dashboards, and active logins. Giving an app broad, always-on browser permissions exposes everything you browse in real time.

![What's at Stake: Broad Browser Bridge vs. ZCode Native](assets/browser-security-comparison.png)

### How `ZCode Native` Protects You vs. `4.2.0`

| Aspect | Traditional / `4.2.0` Bridge | `ZCode Native` |
| --- | --- | --- |
| **Extension permissions** | `debugger`, `tabs`, `tabGroups`, `storage`, `alarms`, `host_permissions` | **`activeTab` + `scripting` only** — physically blind until you click |
| **Background code** | Persistent `service_worker.js` | **None** |
| **Local bridge port** | Always-on fixed-port server while app runs | **Closed by default** — ephemeral `127.0.0.1` port opens only on demand |
| **Auth model** | `Host` + extension `Origin` check | Fresh **256-bit random token** per open (constant-time verify) |
| **Auto-lock / kill switch** | Manual detach / Chrome cancel banner | **5-minute idle auto-close** + **1-click Close Door Now** |
| **Zero-extension option** | Bundled Chromium guest view | **Ephemeral `WKWebView`** (`nonPersistent()`, wipes cookies on close) |
| **AppleScript JS turned off** | Not used (CDP debugger attach) | Safe **`URL + Title` fallback** + `URLSession` fetch for public pages |

---

## The Composer Toggle: Always Know When the Door Is Closed

At the bottom of the chat composer, next to the **Auto Vision / Local OCR** pill, you'll always see the live status of browser access:

- **`Browser: Closed` 🔒** *(default)* — No local bridge port is listening. Agents cannot see what you browse or read your tabs.
- **`Browser: Open` 🔓** *(amber)* — Either the **Ephemeral In-App Reader** or the temporary **`127.0.0.1` extension bridge** is currently active. Click it anytime to inspect the port/token or hit **Close Door Now**.

---

## Two Privacy-First Options (Your Choice)

### Option 1: Ephemeral In-App Reader *(Recommended — Zero Setup)*

Best when you don't want to install a browser extension or touch any Brave/Chrome/Safari settings.

1. Click **`Browser: Closed`** in the chat composer.
2. Click **`Open Ephemeral Reader`**.
3. Sign in or load the page inside the private window (powered by Apple's `WKWebView` with `WKWebsiteDataStore.nonPersistent()`).
4. Click **`Share Page Text to Chat`** to attach the rendered text.
5. Click **`Close & Clear`** — cookies, cache, and session data are **destroyed automatically**.

### Option 2: `activeTab`-Only Companion Extension Bridge

Best when you want to share a **single tab** where you are already signed in inside Brave, Chrome, Edge, or Arc.

1. Click **`Browser: Closed`** → **`Show Extension Folder`** to reveal the bundled MV3 extension (`Contents/Resources/BrowserExtension/`).
2. In Brave/Chrome/Edge/Arc, open `chrome://extensions` (or `brave://extensions`), enable **Developer mode**, click **Load unpacked**, and select the `BrowserExtension` folder.
   - Verify its permissions in the browser: **only** `activeTab` and `scripting` (no browsing history, no `<all_urls>`, no background worker).
3. Whenever you want to share a tab:
   - Click **`Browser: Closed`** → **`Open Door (5m auto-close)`** in `ZCode Native`.
   - Copy the ephemeral **session token** and note the **port**.
   - Click the **ZCode Browser Helper** icon in your browser toolbar, enter the port & token, and click **`Share This Tab`**.
4. When you're done — leave the tab (the browser automatically revokes `activeTab`), click **`Close Door Now`**, or simply wait for the **5-minute idle auto-close**.

---

## What Happens When Brave/Chrome/Safari Blocks AppleScript JS?

All Chromium browsers and Safari turn **off** *Allow JavaScript from Apple Events* by default — that's a good security feature. **ZCode Native never modifies or bypasses that setting.**

When you ask `ZCode Native` to read an active tab while JavaScript from Apple Events is off:
1. It still safely reads the tab's **`URL` and `Title`** (allowed without JS).
2. For **public pages**, it automatically fetches the URL via `URLSession` — no browser setting change required.
3. For **private or JS-rendered pages**, it guides you to use either the **Ephemeral In-App Reader**, the **`activeTab`-only extension**, or (only if you choose) temporarily enabling *Allow JavaScript from Apple Events* in your browser's Developer menu.

---

## Built-In Web Tools & CLI Quick Reference

`ZCode Native` includes pure-Swift, read-only **`WebSearch`** and **`WebFetch`** tools (zero Node, zero Chromium). If a site shows a CAPTCHA or bot challenge, `ZCode Native` never attempts to bypass it — it surfaces the link so you can complete it directly in your browser.

```bash
# List installed macOS browsers detected by ZCode Native
"/Applications/ZCode Native.app/Contents/MacOS/zcode-swift" browsers

# Search the web natively (returns compact Markdown links & snippets)
"/Applications/ZCode Native.app/Contents/MacOS/zcode-swift" websearch "swift 6 actors"

# Fetch a web page as clean, compact text
"/Applications/ZCode Native.app/Contents/MacOS/zcode-swift" webfetch "https://example.com"
```

---

## Related Docs

- [ZCode Native Architecture & Spec](../specs/zcode-mac-swift.md)
- [Mobile Remote Control Guide](mobile-remote-control.md)
