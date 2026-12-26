import { buildWorkspaceDeltaSnapshot, formatSessionStartHookOutput } from "./workspace-delta.js";

async function readStdin(timeoutMs = 1500): Promise<string> {
  return new Promise((resolve) => {
    const chunks: Buffer[] = [];
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      clearTimeout(timer);
      process.stdin.pause();
      resolve(Buffer.concat(chunks).toString("utf8"));
    };
    const timer = setTimeout(finish, timeoutMs);
    timer.unref();
    process.stdin.on("data", (chunk: Buffer | string) => {
      chunks.push(typeof chunk === "string" ? Buffer.from(chunk, "utf8") : chunk);
    });
    process.stdin.on("end", finish);
    process.stdin.on("error", finish);
  });
}

async function main(): Promise<void> {
  try {
    const raw = (await readStdin()).trim();
    const payload = raw ? (JSON.parse(raw) as { cwd?: string }) : {};
    const cwd = typeof payload.cwd === "string" && payload.cwd.trim() ? payload.cwd : process.cwd();
    const snapshot = await buildWorkspaceDeltaSnapshot(cwd);
    if (!snapshot) {
      process.exit(0);
    }
    process.stdout.write(`${formatSessionStartHookOutput(snapshot)}\n`, () => process.exit(0));
  } catch {
    // Fail-open：任何异常都不阻塞会话启动
    process.exit(0);
  }
}

void main();
