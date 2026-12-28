# ZCode v4.2.1 Bug Reports & Codebase Investigation Guide

> **Where issues live:** Issues are disabled on [`zai-org/ZCode`](https://github.com/zai-org/ZCode). All ZCode bug reports are tracked in [`zai-org/feedback`](https://github.com/zai-org/feedback).
>
> **Where the v4.2.1 code lives:** The latest public source tag in `zai-org/ZCode` is `v4.0.0` (while `main` in this fork contains the native Swift app in `apps/zcode-mac`). The installed `/Applications/ZCode.app` on this machine is **v4.2.1**. To investigate v4.2.1:
> 1. Use `v4.0.0` in git (`git grep <pattern> v4.0.0 -- packages/...` or `git worktree add`) to locate the exact TypeScript modules and architecture.
> 2. Extract `/Applications/ZCode.app/Contents/Resources/app.asar` (e.g. `npx @electron/asar extract /Applications/ZCode.app/Contents/Resources/app.asar /tmp/zcode-4.2.1`) to verify the exact `4.2.1` implementation and any changes since `v4.0.0`.

---

## Located Issues (`zai-org/feedback`)

| # | State | Title | Link |
| --- | --- | --- | --- |
| 1771 | Open | `[Bug] [CRITICAL] Subagent is marked as completed while it is still working and has not finished its whole task` | https://github.com/zai-org/feedback/issues/1771 |
| 1768 | Open | `[Bug] Expanded task header does not stay pinned to the top when scrolling, so long tasks are hard to collapse` | https://github.com/zai-org/feedback/issues/1768 |
| 1765 | Open | `[Bug] Interrupted or failed subagents cannot be resumed after a stopped session or app exit, and the session loses track of their work` | https://github.com/zai-org/feedback/issues/1765 |
| 1760 | Open | `[Bug] Folder of a removed project cannot be deleted until ZCode is restarted` | https://github.com/zai-org/feedback/issues/1760 |
| 1759 | Open | `[Bug] No option to permanently delete a removed project, only Restore is available` | https://github.com/zai-org/feedback/issues/1759 |
| 1741 | Open | `[Bug] Mobile remote control (remote/v4) shows projects in a different order than the ZCode desktop app` | https://github.com/zai-org/feedback/issues/1741 |
| 1448 | Open | `[Bug] Mobile Remote Control Is Unstable: QR/Token Connection Fails, Frequent Disconnects, Projects Missing or Unsorted, and Task Status Not Visible` | https://github.com/zai-org/feedback/issues/1448 |

### Quick `gh` Lookup Commands

```bash
# View full body & comments for any issue
gh issue view 1771 -R zai-org/feedback --comments

# Search all open 4.2.1 issues
gh search issues --repo zai-org/feedback "4.2.1" --state open --limit 30 --json number,title,url
```

---

## How to Investigate Each Bug in the Codebase

### 1. Subagent marked as completed while still working ([#1771](https://github.com/zai-org/feedback/issues/1771))

- **Likely packages (`v4.0.0`):** `packages/session-control`, `packages/services`, `packages/ui`, `packages/web`
- **What to look for:**
  - Where a subagent's lifecycle/status transitions to `completed` (e.g., on first assistant turn end, tool-dispatch return, or stream chunk vs. actual child process / background task / tool-call completion).
  - Race conditions between parent session orchestration and child subagent state updates or UI status pills.
- **Search commands:**
  ```bash
  git grep -n "subagent" v4.0.0 -- packages/session-control packages/services
  git grep -n "completed" v4.0.0 -- packages/session-control
  ```
- **In v4.2.1 (`app.asar`):** Search the extracted bundle for the subagent status reducer/store and check what event triggers `completed` before all child turns or background commands finish.

---

### 2. Expanded task header does not stay pinned when scrolling ([#1768](https://github.com/zai-org/feedback/issues/1768))

- **Likely packages (`v4.0.0`):** `packages/ui`, `packages/web`
- **What to look for:**
  - The collapsible task card / accordion header component in the message or task list.
  - Missing `position: sticky; top: 0; z-index: ...` on the header, or an ancestor scroll container using `overflow: hidden` / `overflow: clip` / transform that breaks CSS `sticky` positioning.
- **Search commands:**
  ```bash
  git grep -n "sticky" v4.0.0 -- packages/ui packages/web
  git grep -n -E "collapse|expanded" v4.0.0 -- packages/ui
  ```
- **In v4.2.1 (`app.asar`):** Inspect the rendered task header component in DevTools or grep the extracted renderer bundle/CSS for the task container's `overflow` and `sticky` rules.

---

### 3. Interrupted or failed subagents cannot be resumed after stop/exit ([#1765](https://github.com/zai-org/feedback/issues/1765))

- **Likely packages (`v4.0.0`):** `packages/session-control`, `packages/services`, `packages/server`
- **What to look for:**
  - Whether subagent conversation IDs, checkpoints, or parent-child links are persisted to SQLite/disk before completion, or only kept in memory.
  - Startup/rehydrate logic on app launch or session resume: whether interrupted/failed subagents are filtered out, marked terminal, or lack a `resume` handler.
- **Search commands:**
  ```bash
  git grep -n -E "resume|interrupted|subagent" v4.0.0 -- packages/session-control packages/services packages/server
  ```
- **In v4.2.1 (`app.asar`):** Check the session persistence schema/queries and subagent registry initialization on app boot.

---

### 4. Folder of a removed project cannot be deleted until ZCode is restarted ([#1760](https://github.com/zai-org/feedback/issues/1760))

- **Likely packages (`v4.0.0`):** `packages/desktop`, `packages/services`, `packages/server`
- **What to look for:**
  - File watchers (`fs.watch`, `chokidar`, native watchers), open file descriptors, terminal/PTY `cwd`, or SQLite/LSP/git child processes still holding a handle inside the project directory after the project is removed from the workspace list.
  - Missing cleanup hook when a project is soft-removed/archived.
- **Search commands:**
  ```bash
  git grep -n -E "watch|chokidar|unwatch" v4.0.0 -- packages/desktop packages/services packages/server
  git grep -n -E "removeProject|deleteProject" v4.0.0 -- packages/
  ```
- **In v4.2.1 (`app.asar`):** Trace the project removal IPC/RPC handler and verify whether watcher/PTY/git-status handles are closed synchronously on removal.

---

### 5. No option to permanently delete a removed project, only Restore is available ([#1759](https://github.com/zai-org/feedback/issues/1759))

- **Likely packages (`v4.0.0`):** `packages/ui`, `packages/web`, `packages/services`, `packages/server`
- **What to look for:**
  - The "Removed / Archived Projects" UI list and context menu/buttons (which only wire up `Restore`).
  - Backend RPC/service methods to see if a hard-delete method already exists (and is just unexposed in UI) or needs to be added (along with cascading cleanup of project metadata/sessions).
- **Search commands:**
  ```bash
  git grep -n -E "Restore|restoreProject|removedProjects" v4.0.0 -- packages/ui packages/web packages/services
  ```
- **In v4.2.1 (`app.asar`):** Search the renderer bundle for the `Restore` action label and trace the corresponding project store/API actions.

---

### 6. Mobile remote control (`remote/v4`) shows projects in a different order than desktop ([#1741](https://github.com/zai-org/feedback/issues/1741))

- **Likely packages (`v4.0.0`):** `packages/web-share`, `packages/share-ui`, `packages/server`, `packages/client`, `packages/web`
- **What to look for:**
  - How desktop sorts/persists project order (e.g., manual drag order, `updatedAt`, `lastOpenedAt`, or localStorage/settings) vs. how the `remote/v4` endpoint or mobile UI sorts the project list (e.g., raw DB order, `createdAt`, or alphabetical).
- **Search commands:**
  ```bash
  git grep -n "remote/v4" v4.0.0 -- packages/
  git grep -n -E "sort|order" v4.0.0 -- packages/web-share packages/share-ui packages/server
  ```
- **In v4.2.1 (`app.asar`):** Compare the desktop project-list selector against the `remote/v4` server serializer and mobile client list rendering.

---

### 7. Mobile Remote Control unstable: QR/token, disconnects, missing/unsorted projects, task status ([#1448](https://github.com/zai-org/feedback/issues/1448))

- **Likely packages (`v4.0.0`):** `packages/web-share`, `packages/share-ui`, `packages/server`, `packages/rpc`, `packages/client`
- **What to look for:**
  - **QR/Token connection:** Token expiry/TTL, relay/tunnel URL generation, and auth handshake validation.
  - **Frequent disconnects:** WebSocket/SSE heartbeat/ping-pong timeouts, lack of exponential backoff/reconnect, or state resync gaps after reconnect.
  - **Projects missing/unsorted & task status:** Initial snapshot payload vs. incremental event stream—whether task/session status updates and full project lists are included in the sync payload and re-fetched on reconnect.
- **Search commands:**
  ```bash
  git grep -n -E "qr|QRCode|remote" v4.0.0 -- packages/web-share packages/share-ui packages/server
  git grep -n -E "reconnect|heartbeat|ping" v4.0.0 -- packages/web-share packages/server packages/rpc
  ```
- **In v4.2.1 (`app.asar`):** Inspect the `remote/v4` server & relay client in the extracted `app.asar` to trace WebSocket lifecycle, token validation, and state-sync events.
