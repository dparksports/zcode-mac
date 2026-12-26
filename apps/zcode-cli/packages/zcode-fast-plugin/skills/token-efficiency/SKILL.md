---
name: token-efficiency
description: Use when working on multi-file codebases, long coding sessions, or noisy build/test loops to cut token usage and LLM turns with outline-first reads, batched searches, concurrent checks, and prompt-cache hygiene.
---

# ZCode Token Efficiency Workflow

Minimize LLM round-trips and fresh uncached input tokens while preserving ZCode's native file-rewind and diff UI:

1. **Read the SessionStart workspace snapshot first** before running `ls`, `find`, or reading root manifests. ZCode already injects Git state; `zcode-fast` adds the 2-level layout and project scripts.
2. **Outline before reading large or unfamiliar files**:
   - For unknown-length files, files over ~600 lines, or `>=3` files to explore, call `quick_outline` (or `mode: "skeleton"` for signatures) or `batch_search` first.
   - Then use native `Read` with targeted `offset`/`limit` ranges (or `read_slices` for symbol bodies and tiny ranges).
   - Never fan out whole-file `Read` calls blindly after `glob`.
3. **Batch same-turn searches and read-only git queries**:
   - Pack `>=2` `text`, `regex`, `symbol`, `glob`, `fuzzy`, or read-only `git` queries into a single `batch_search` call. Start broad searches with `outputMode: "files_with_matches"` or `"count"`.
4. **Keep file mutations on native ZCode tools**:
   - Use ZCode's native `Edit` / `Write` / `ApplyPatch` so file-rewind checkpoints, `readFileState`, and diff cards stay intact.
5. **Run concurrent build/lint/test checks with `run_checks`**:
   - Pack `>=2` independent checks (or any check producing verbose logs) into `run_checks` (`outputMode: "compact"`). Passing logs collapse to one line; failures preserve head/tail errors and hydrate `±2` source lines around compiler errors.
   - Full truncated output is written to a private spill file; inspect it with ranged `Read` or `batch_search` if needed.
6. **Protect prompt cache in long sessions (`>150k` tokens)**:
   - Avoid loading bulk screenshots or media directly into `>150k`-token main sessions; delegate visual QA/OCR audits to a subagent returning concise text findings.
   - Suggest `/compact` before transitioning from exploration or visual debugging into long implementation.
