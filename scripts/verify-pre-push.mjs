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

await checkPushWorktree();

console.log("[verify:pre-push] Running Swift tests (apps/zcode-mac)...");
await runCmd("swift", [
  "test",
  "--package-path",
  "apps/zcode-mac",
  "--disable-xctest",
  "--enable-swift-testing",
]);
