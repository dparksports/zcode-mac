# ZCode Mac

> **Ludicrously fast, token-optimized ZCode — native for Apple Macs.**
>
> Zero Electron · Zero Node · Pure Swift 6 · Shared `~/.zcode/` State · Token Saver Ready

**ZCode Mac** is a streamlined, pure-Swift macOS fork of **ZCode**:

1. **Native Swift 6 macOS App (`ZCode Mac`)** — zero Electron, zero Chromium, zero external `node` dependency, `0` external Swift packages (**~3.2 MB** unpacked `.app`, **~2.1 MB** `.dmg`).
2. **Pure Swift Multi-Turn Agent & Native Auth** — `URLSession` SSE streaming (`Anthropic` + `OpenAI/Z.AI/BigModel`), native browser OAuth + Coding Plan PATs, read-only `CryptoKit` import from `~/.zcode/v2/credentials.json`, inline mid-session model switching, native block Markdown rendering, and 7 built-in workspace tools (`Read`, `Outline`, `Glob`, `Grep`, `Edit`, `Write`, `Bash`).
3. **Native `Token Saver` Runtime** — built-in output compaction & error hydration, structural outlining, disjoint-path parallel scheduling, `≤1 KB` workspace layout snapshotting, and 5-minute cache-TTL `microcompact`.
4. **Mobile Remote Control** — dual-mode remote monitoring & control (**Official ZCode Cloud Relay** default for anywhere access + **Local LAN / Tailscale** companion server) with QR pairing; see [Mobile Remote Control Guide](docs/mobile-remote-control.md).
5. **Auto-Pilot Life Support & Flash-First Model Cascade** — durable auto-resume for quota-exhausted and interrupted long jobs (100–400+ hours), weekly-quota-aware scheduling, a menu-bar resident with Launch at Login, on-battery warnings, occasional major-update digests, and automatic `GLM-5.3-Flash → GLM-5.3 → GLM-5.4` escalation when the agent struggles (details below).

Licensed under **Apache License 2.0** ([LICENSE](LICENSE)) · Releases: [dparksports/zode-native](https://github.com/dparksports/zode-native/releases)

---

## Resource Efficiency & Speed (`ZCode Mac`)

![ZCode Mac Swift 6 Resource and Speed Efficiency](docs/assets/native-swift-efficiency.png)

By replacing Electron (`240 MB` Chromium + 4 helper processes) and `node_modules` with native Apple system frameworks (**SwiftUI**, **AppKit**, **Foundation**, **Security**, **CryptoKit**, **SQLite3**, **Darwin `forkpty`**):

- **~99.5% smaller `.app` bundle** and **~99% smaller `.dmg` installer** compared to the Electron build.
- **Zero Chromium / Node helper overhead**: Native 3-column `NavigationSplitView`, `URLSession` SSE streaming, Keychain-backed credentials (`Security.framework`), system `/usr/lib/libsqlite3.dylib` for `~/.zcode/`, and direct Darwin `forkpty` terminal sessions.
- **Zero migration**: Reads `~/.zcode/v2/setting.json`, `~/.zcode/v2/tasks-index.sqlite` (read-only), `~/.zcode/cli/db/db.sqlite` (read-only), and `~/.zcode/cli/rollout/model-io-*.jsonl` telemetry, while storing native sessions in `~/.zcode/native/sessions.sqlite`.
- **Clean Apple Silicon signing**: Built and verified with `codesign --force --deep --sign -` + `codesign --verify --deep --strict` in [apps/zcode-mac/scripts/build-dmg.sh](apps/zcode-mac/scripts/build-dmg.sh).

---

## Architecture Overview

![ZCode Token Saver and zcode-fast Architecture](docs/assets/token-saver-architecture.png)

---

## How It Reduces Token Usage

![Standard vs. Token Saver Optimization Pipeline](docs/assets/token-optimization-pipeline.png)

Switch **Token Optimization Mode** between `Standard` and `Token Saver` in **Settings (`⌘,`) → Token Saver**:

1. **`Bash` Output Compaction & Error Hydration** ([OutputCompactor.swift](apps/zcode-mac/Sources/ZCodeCore/OutputCompactor.swift))
   - Strips ANSI escape codes and `\r` progress-bar spinner overwrites.
   - Folds noisy passing test/build lines while preserving full raw output for UI inspection.
   - On failure, hydrates up to **3** in-workspace `file:line` error sites with **`±2` lines** of source context so the model can fix errors without spending extra `Read` turns.
2. **Structural `Outline` Tool** ([StructuralOutliner.swift](apps/zcode-mac/Sources/ZCodeCore/StructuralOutliner.swift))
   - Extracts symbol signatures and line ranges (Swift, TypeScript/JavaScript, Python, Go, Rust, Java/Kotlin, Markdown, JSON).
3. **Once-Per-Session `≤1 KB` Workspace Layout Snapshot** ([WorkspaceSnapshotter.swift](apps/zcode-mac/Sources/ZCodeCore/WorkspaceSnapshotter.swift))
   - Captures a 2-level directory overview, detected build/test scripts, and Git branch/dirty count within a **1,024-byte** cap.
4. **Disjoint-Path Parallel Tool Scheduling** ([ParallelToolScheduler.swift](apps/zcode-mac/Sources/ZCodeCore/ParallelToolScheduler.swift))
   - Runs read-only calls and `Edit`/`Write` mutations targeting **distinct file paths** concurrently in one turn (while strictly serializing colliding file paths).
5. **5-Minute Cache-TTL-Aligned `microcompact` & `>150K` `/compact` Cue** ([Microcompactor.swift](apps/zcode-mac/Sources/ZCodeCore/Microcompactor.swift))
   - Aligns stale tool-result pruning to a **5-minute** idle threshold (matching ephemeral prompt-cache TTL), avoiding warm-cache invalidation during active streaks.
6. **Offline Telemetry Benchmark** ([TokenBenchmarkAnalyzer.swift](apps/zcode-mac/Sources/ZCodeCore/TokenBenchmarkAnalyzer.swift))
   - `zcode-swift benchmark` analyzes `~/.zcode/cli/rollout/model-io-*.jsonl` sessions for turns vs. logical actions, batching ratio, per-tool payload bytes, and prompt-cache hit rate.

---

## Auto-Pilot Life Support & Model Cascade (`ZCode Mac`)

Long unattended jobs used to die at quota exhaustion or interruption. With **Auto-Pilot** (off by default — composer toggle or **Settings → Auto-Pilot & cascade**):

1. **Durable Auto-Resume** ([AppViewModel.swift](apps/zcode-mac/Sources/ZCodeMac/AppViewModel.swift))
   - HTTP `429` arms a resume in a new `native_resume_queue` table inside the app-owned `~/.zcode/native/sessions.sqlite`, so it survives restarts; the legacy one-shot `quotaAutoResume` preference migrates into it once on launch. Weekly-quota exhaustion waits for the **weekly** reset (`nextResetTime`), not just the 5-hour bucket; a one-shot timer plus a 60-second tick re-probe quota, fire one session at a time, and catch up after sleep/wake or relaunch (with an honest "wasn't running at the renewal time" notice).
2. **Interrupted-Job Continuation** — quitting mid-turn, crash recovery, and turn-limit pauses all auto-continue under a visible **Auto-continuing (N) — Stop** banner; every resumed turn opens with a brief **done / next / issues / plan** status summary.
3. **Occasional Major Updates** — while a task runs unattended, the agent is asked for a progress digest at a configurable cadence (default 30 min) via the live steering inbox: at most one notification per window, never per-step noise; emergencies always break through.
4. **Menu-Bar Resident & Power** ([ZCodeMacApp.swift](apps/zcode-mac/Sources/ZCodeMac/ZCodeMacApp.swift), [PowerSourceMonitor.swift](apps/zcode-mac/Sources/ZCodeMac/PowerSourceMonitor.swift)) — a `MenuBarExtra` status item (`● N tasks running · Weekly X% · next resume in …`) keeps the app alive with all windows closed; optional `SMAppService` **Launch at Login** covers reboots; a Foundation power assertion blocks idle sleep mid-turn; IOKit polling raises a **plug in your Mac** warning whenever armed work runs on battery.
5. **Flash-First Model Cascade** (default on for GLM coding plans) — new tasks start on `GLM-5.3-Flash` and escalate **`→ GLM-5.3 → GLM-5.4`** when the agent struggles: a tool-loop halt, two consecutive identical-call nudges, or two consecutive provider-error turns. Turn-limit pauses never escalate (long jobs aren't struggling); tiers are sticky per task and survive relaunch; an explicit picker/`/model` choice pins the model; three loops at the top tier stop with a needs-attention notice. Transient HTTP retries back off exponentially (`0.9 s → 1.8 s → 3.6 s`, jittered) ([DirectLLMClient.swift](apps/zcode-mac/Sources/ZCodeCore/DirectLLMClient.swift)).
6. **Guardrails** — Auto-Pilot never bypasses interaction-mode tool-approval gates; 3 consecutive failed continuations (or 5 exhausted resume attempts) disarm it with a needs-attention notice.

---

## Quick Start

### Install `ZCode Mac` (macOS Apple Silicon)

Download the latest `.dmg` from [Releases](https://github.com/dparksports/zode-native/releases), or build and test locally:

```bash
# Run Swift unit tests
swift test --package-path apps/zcode-mac --disable-xctest --enable-swift-testing

# Build ZCode Mac.app + ZCode-Mac-<version>-mac-arm64.dmg
bash apps/zcode-mac/scripts/build-dmg.sh 2026.12.26.2

# Run the standalone native CLI tools
"apps/zcode-mac/dist/ZCode Mac.app/Contents/MacOS/zcode-swift" ask "summarize this repo"
"apps/zcode-mac/dist/ZCode Mac.app/Contents/MacOS/zcode-swift" benchmark
"apps/zcode-mac/dist/ZCode Mac.app/Contents/MacOS/zcode-swift" snapshot .
```

---

## License & Attribution

Licensed under the **Apache License 2.0**. See [LICENSE](LICENSE) and [NOTICE.md](NOTICE.md).

Special thanks to the teams at **[Z.AI](https://z.ai)** for creating the original **[ZCode](https://github.com/zai-org/ZCode)** project, Coding Plan services, and open-source foundation. All upstream ZCode code, trademarks, and original copyrights remain the property of their respective authors at Z.AI and contributors under the Apache License 2.0.

---

Copyright © 2026 Z.AI (upstream ZCode) & Dan Park (ZCode Mac fork).
Released under the [Apache License 2.0](LICENSE).
Made with ❤️ in California.
