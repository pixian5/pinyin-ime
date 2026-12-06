#!/usr/bin/env node
// 候选生成性能基线：对常驻生产 CLI 逐条计时，测 P50/P95/P99/mean。
//
// 口径：
//   - 进程只启动一次，20 条预热全部丢弃，再测 200 条；
//   - 每条从写入 stdin 到读到该条候选行计时，包含本机管道 IPC；
//   - 不包含进程启动、词典加载（这些由预热吸收）。
//
// 为什么用常驻 CLI：fcitx5 addon 的真实入口需要桌面/UI 事件循环，无法在
// 无头环境直接调用；CLI 与 addon 共用 libime PinyinContext 候选生成主路径，
// 是当前可脚本化的最接近 API。绝对值因此略高于 addon 内部纯计算。
//
// 用法：
//   npm run bench:perf
//   PINYIN_IME_CLI=/path/to/pinyin_ime_cli npm run bench:perf
//
// 输出一行 PERF，并追加 bench/perf-history.tsv（时间戳/版本/mode/四值）。

const fs = require("fs");
const os = require("os");
const path = require("path");
const { spawn } = require("child_process");
const readline = require("readline");

const ROOT = path.resolve(__dirname, "..", "..");
const N = 200;
const WARMUP = 20;
const CASES_FILE = path.join(__dirname, "cases.txt");
const HISTORY_FILE = path.join(ROOT, "bench", "perf-history.tsv");
const VERSION_FILE = path.join(ROOT, "VERSION");

function fail(msg) {
  console.error(`PERF FAIL: ${msg}`);
  process.exit(1);
}

function resolveCli() {
  const explicit = process.env.PINYIN_IME_CLI;
  const candidates = explicit
    ? [explicit]
    : [
        path.join(ROOT, "cpp", "build", "pinyin_ime_cli"),
        path.join(ROOT, "build", "pinyin_ime_cli"),
        path.join(ROOT, "pinyin-ime", "pinyin_ime_cli"),
        path.join(ROOT, "bin", "pinyin_ime_cli"),
      ];
  for (const p of candidates) {
    try {
      fs.accessSync(p, fs.constants.X_OK);
      return p;
    } catch (_) {}
  }
  return null;
}

function readCases() {
  if (!fs.existsSync(CASES_FILE)) fail(`缺少用例文件 ${CASES_FILE}`);
  const cases = fs
    .readFileSync(CASES_FILE, "utf8")
    .split(/\r?\n/)
    .map((s) => s.trim())
    .filter((s) => s && !s.startsWith("#"));
  if (cases.length < WARMUP + N) {
    fail(`用例不足：需要 ${WARMUP + N} 条（预热 ${WARMUP} + 测量 ${N}），实际 ${cases.length}`);
  }
  return cases.slice(0, WARMUP + N);
}

function readVersion() {
  try {
    return fs.readFileSync(VERSION_FILE, "utf8").trim() || "unknown";
  } catch (_) {
    return "unknown";
  }
}

// 最近秩百分位：p50=第100个，p95=第190个，p99=第198个（N=200）。
function percentile(sorted, p) {
  const rank = Math.ceil((p / 100) * sorted.length);
  return sorted[Math.max(0, Math.min(sorted.length - 1, rank - 1))];
}

function fmt(x) {
  return Number(x).toFixed(3);
}

function timestamp() {
  const d = new Date();
  const off = -d.getTimezoneOffset();
  const sign = off >= 0 ? "+" : "-";
  const pad = (n) => String(Math.floor(Math.abs(n))).padStart(2, "0");
  const local = new Date(d.getTime() + off * 60000)
    .toISOString()
    .replace("Z", "");
  return `${local}${sign}${pad(off / 60)}:${pad(off % 60)}`;
}

function readMemTotal() {
  try {
    const line = fs.readFileSync("/proc/meminfo", "utf8")
      .split("\n").find((l) => l.startsWith("MemTotal:"));
    return line ? line.split(":").slice(1).join(":").trim() : "unknown";
  } catch (_) {
    return "unknown";
  }
}

function readLoad1() {
  try {
    return fs.readFileSync("/proc/loadavg", "utf8").trim().split(/\s+/)[0] || "unknown";
  } catch (_) {
    return "unknown";
  }
}

function appendHistory(version, stats) {
  const header = "timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\n";
  const cpu = (os.cpus()[0] && os.cpus()[0].model) || "unknown";
  const cores = os.cpus().length;
  const hostFingerprint = `${cpu}|${cores}|${readMemTotal()}`;
  const row = [
    timestamp(),
    version,
    "ipc",
    fmt(stats.p50),
    fmt(stats.p95),
    fmt(stats.p99),
    fmt(stats.mean),
    "-",
    "0.000",
    "0.000",
    cpu,
    String(cores),
    os.hostname(),
    hostFingerprint,
    readLoad1(),
  ].join("\t");
  if (!fs.existsSync(HISTORY_FILE) || fs.statSync(HISTORY_FILE).size === 0) {
    fs.mkdirSync(path.dirname(HISTORY_FILE), { recursive: true });
    fs.writeFileSync(HISTORY_FILE, header, "utf8");
  } else {
    // v0.9.320：旧 10/13 列补空到 15 列，避免新行错列。
    const lines = fs.readFileSync(HISTORY_FILE, "utf8").split(/\r?\n/);
    if (lines.length && !lines[0].includes("load1")) {
      const migrated = [header.trimEnd()];
      for (const line of lines.slice(1)) {
        if (!line) continue;
        const cols = line.split("\t");
        if (cols.length === 6) cols.splice(2, 0, "ipc");
        if (cols.length === 7) cols.push("-", "0.000", "0.000");
        if (cols.length === 10) cols.push("-", "-", "-");
        if (cols.length === 13) cols.push("-", "-");
        if (cols.length === 14) cols.push("-");
        if (cols.length === 15) migrated.push(cols.join("\t"));
      }
      fs.writeFileSync(HISTORY_FILE, migrated.join("\n") + "\n", "utf8");
    }
  }
  fs.appendFileSync(HISTORY_FILE, row + "\n", "utf8");
}

async function main() {
  const cli = resolveCli();
  if (!cli) {
    fail(
      "找不到 pinyin_ime_cli；请设置 PINYIN_IME_CLI=/path/to/pinyin_ime_cli，" +
        "或先构建 cpp/build/pinyin_ime_cli"
    );
  }
  const cases = readCases();
  const version = readVersion();

  console.error(`PERF: cli=${cli}`);
  console.error(`PERF: cases=${CASES_FILE} warmup=${WARMUP} n=${N}`);

  const child = spawn(cli, ["--quiet"], {
    cwd: ROOT,
    stdio: ["pipe", "pipe", "pipe"],
  });

  let stderr = "";
  child.stderr.on("data", (d) => {
    stderr += d.toString();
    if (stderr.length > 8192) stderr = stderr.slice(-8192);
  });

  const rl = readline.createInterface({ input: child.stdout });
  const lineQueue = [];
  const waiters = [];
  rl.on("line", (line) => {
    const w = waiters.shift();
    if (w) w.resolve(line);
    else lineQueue.push(line);
  });

  let spawnError = null;
  child.on("error", (err) => {
    spawnError = err;
    while (waiters.length) waiters.shift().reject(err);
  });
  child.on("exit", (code, signal) => {
    const err = new Error(
      `CLI 提前退出 code=${code} signal=${signal || "-"}${
        stderr ? ` stderr=${stderr.trim()}` : ""
      }`
    );
    while (waiters.length) waiters.shift().reject(err);
  });

  function readLine(timeoutMs = 15000) {
    if (lineQueue.length) return Promise.resolve(lineQueue.shift());
    if (spawnError) return Promise.reject(spawnError);
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error(`等待候选行超时（${timeoutMs}ms）`));
      }, timeoutMs);
      waiters.push({
        resolve: (line) => {
          clearTimeout(timer);
          resolve(line);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        },
      });
    });
  }

  async function one(query) {
    const t0 = process.hrtime.bigint();
    child.stdin.write(query + "\n");
    await readLine();
    const t1 = process.hrtime.bigint();
    return Number(t1 - t0) / 1e6;
  }

  try {
    for (let i = 0; i < WARMUP; i++) await one(cases[i]);
    const times = [];
    for (let i = 0; i < N; i++) times.push(await one(cases[WARMUP + i]));
    child.stdin.end();

    const sorted = [...times].sort((a, b) => a - b);
    const stats = {
      p50: percentile(sorted, 50),
      p95: percentile(sorted, 95),
      p99: percentile(sorted, 99),
      mean: times.reduce((a, b) => a + b, 0) / times.length,
    };

    const line =
      `PERF: p50 ${fmt(stats.p50)}ms | p95 ${fmt(stats.p95)}ms | ` +
      `p99 ${fmt(stats.p99)}ms | mean ${fmt(stats.mean)}ms | n=${N}`;
    console.log(line);
    appendHistory(version, stats);
    console.error(`PERF: history=${HISTORY_FILE} version=${version}`);
  } finally {
    if (!child.killed) child.kill("SIGTERM");
  }
}

main().catch((err) => fail(err && err.stack ? err.stack : String(err)));
