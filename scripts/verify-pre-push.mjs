import { execFile } from "node:child_process";
import { promisify } from "node:util";
import { checkPushWorktree } from "./check-push-worktree.mjs";

const exec = promisify(execFile);

async function runCmd(cmd, args) {
  const { stdout, stderr } = await exec(cmd, args, {
    maxBuffer: 32 * 1024 * 1024,
    env: process.env,
  });
  if (stdout) process.stdout.write(stdout);
  if (stderr) process.stderr.write(stderr);
}

async function resolveChangedFiles() {
  const stdin = process.env.ZCODE_PRE_PUSH_STDIN ?? "";
  let baseSha = "";
  for (const line of stdin.split(/\r?\n/u).filter((s) => s.trim())) {
    const parts = line.trim().split(/\s+/u);
    if (parts.length === 4 && !/^0+$/u.test(parts[3])) {
      baseSha = parts[3];
      break;
    }
  }
  if (!baseSha) {
    try {
      const { stdout } = await exec("git", ["merge-base", "HEAD", "origin/main"]);
      baseSha = stdout.trim();
    } catch {
      return null;
    }
  }
  if (!baseSha) return null;
  const { stdout } = await exec("git", ["diff", "--name-only", `${baseSha}..HEAD`]);
  return stdout
    .split(/\r?\n/u)
    .map((s) => s.trim())
    .filter(Boolean);
}

await checkPushWorktree();

const changed = await resolveChangedFiles();
const macChanged = changed === null || changed.some((file) => file.startsWith("apps/zcode-mac/"));
const jsChanged =
  changed === null ||
  changed.some(
    (file) =>
      file.startsWith("apps/zcode-cli/") ||
      file.startsWith("packages/") ||
      file.startsWith("scripts/") ||
      file === "package.json" ||
      file === "pnpm-workspace.yaml" ||
      file === "pnpm-lock.yaml" ||
      file === "architecture-policy.yaml",
  );

if (macChanged) {
  console.log("[verify:pre-push] Running Swift tests (apps/zcode-mac)...");
  await runCmd("swift", [
    "test",
    "--package-path",
    "apps/zcode-mac",
    "--disable-xctest",
    "--enable-swift-testing",
  ]);
}

if (!jsChanged) {
  console.log("[verify:pre-push] No JS/TS changes detected — skipping JS checks.");
  process.exit(0);
}

console.log("[verify:pre-push] JS/TS changes detected — running JS checks...");
await runCmd("pnpm", ["run", "lint"]);
await runCmd("pnpm", ["run", "docs:stale-phrases:check"]);
await runCmd("pnpm", ["run", "db:schema:check"]);
await runCmd("pnpm", ["run", "test:architecture"]);
await runCmd("pnpm", ["run", "architecture:check", "--", "--changed"]);
await runCmd("pnpm", ["run", "test:engineering:affected", "--scope", "push"]);
