#!/usr/bin/env node
// v0.9.304：decode 分环境门禁 + 余量带。跑缩减版 10 句（100 次 A/B），
// 同时校验“相对收益”“绝对耗时”和“阈值余量”，防止误红/真回归混在一起。
// 阈值统一从 bench/perf/thresholds.json 读取；本地/CI 的 abs 都不得高于 cap。
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

// 双慢自检样本：batch 5ms / fastpath 50ms，delta -90%，必须被绝对阈值挡下。
const DBL_SLOW = { batchP50: 5.0, batchP95: 6.0, fastP50: 50.0, fastP95: 60.0 };
// 稳定门禁的单次采样用 --defer-abs：绝对阈值留到 10 次中位数再判，
// 避免一次离群 p95 直接把整轮判红；相对收益/差异仍单次硬失败。
const deferAbs = process.argv.includes('--defer-abs');

const root = path.resolve(__dirname, '..', '..');
const historyFile = path.join(root, 'bench', 'perf-history.tsv');
const versionFile = path.join(root, 'VERSION');
// v0.9.370：表头补齐第 16 列 gate，与 scripts/gate-stable.sh 写入侧保持一致。
// v0.9.374：表头再补第 17 列 judge（ratio/abs），让回放能区分「这条是 ratio 判的」
// 还是「abs 判的」——否则回放会把 abs 行套 ratio 阈值，凭空造出 fail。
// 之前这里只有 15 列，快测先跑时会把 history 建成 15 列表头，stable 再迁移成
// 16 列并把快测行标成 unknown，导致快测行永远没有 ok 标记。
const HISTORY_HEADER = 'timestamp\tversion\tmode\tp50_ms\tp95_ms\tp99_ms\tmean_ms\tenv\tthr_ms\tmargin_pct\tcpu_model\tcpu_cores\thost_name\thost\tload1\tgate\tjudge\tdata\trun_id\trun_attempt\n';
// v0.9.403：第 19 列 run_id（CI 用 GITHUB_RUN_ID，本机 `-`），用于精确聚 run。
// v0.9.411：第 20 列 run_attempt（CI 用 GITHUB_RUN_ATTEMPT，本机 `-`），区分重跑。
// v0.9.389：第 18 列 data（host=CLI 自解析，chroot=pin 了 chroot 参考数据）。
// 两套数据实测 p95 差 3.6~9.6%，与 15% 的 ratio 容差同量级；行里没有这一列，
// 混表之后就再也分不清某条基线到底站哪套数据上了。
const dataMode = (() => {
  const raw = (process.env.PINYIN_IME_GATE_DATA || 'host').trim().toLowerCase();
  if (raw === 'chroot') return 'chroot';
  if (raw === 'host' || raw === 'default' || raw === '') return 'host';
  fail(`PINYIN_IME_GATE_DATA 非法: ${raw}（host|chroot）`);
  return 'host';
})();
const cli = process.env.PINYIN_IME_CLI || path.join(root, 'cpp/build/pinyin_ime_cli');
// v0.9.562：与 scripts/quality_check.py、scripts/latency_probe.cpp 用同一组候选，
// 覆盖 aarch64 / openEuler(/usr/lib64) / 数据只在 /usr/share 的发行版。
// 顺序保持「历史路径优先」，现有机器选到的文件逐字不变。
const candidates = [
  process.env.PINYIN_IME_LM,
  '/usr/share/libime/zh_CN.lm',
  '/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm',
  '/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm',
  '/usr/lib/libime/zh_CN.lm',
  '/usr/lib64/libime/zh_CN.lm',
  '/usr/share/libime/sc.lm',
].filter(Boolean);
const dicts = [
  process.env.PINYIN_IME_DICT,
  '/usr/share/libime/sc.dict',
  '/usr/lib/x86_64-linux-gnu/libime/sc.dict',
  '/usr/lib/aarch64-linux-gnu/libime/sc.dict',
  '/usr/lib/libime/sc.dict',
  '/usr/lib64/libime/sc.dict',
].filter(Boolean);
const pick = (list) => list.find((p) => fs.existsSync(p));
const lm = pick(candidates);
const dict = pick(dicts);

function fail(msg) {
  console.error(`DECODE GATE FAIL: ${msg}`);
  process.exit(1);
}

const thresholdFile = process.env.PINYIN_IME_THRESHOLD_CONFIG ||
  path.join(root, 'bench', 'perf', 'thresholds.json');
let THRESHOLDS;
try {
  THRESHOLDS = JSON.parse(fs.readFileSync(thresholdFile, 'utf8'));
} catch (err) {
  fail(`无法读取阈值配置 ${thresholdFile}: ${err.message}`);
}
function thresholdNumber(key) {
  const value = Number(THRESHOLDS[key]);
  if (!Number.isFinite(value) || value <= 0) fail(`阈值字段 ${key} 非法: ${THRESHOLDS[key]}`);
  return value;
}
const THRESHOLD_CAP_MS = thresholdNumber('cap_ms');
const THRESHOLD_LOCAL_ABS_MS = thresholdNumber('local_abs_ms');
const THRESHOLD_CI_ABS_MS = thresholdNumber('ci_abs_ms');
const ABS_BATCH_P50_MS = thresholdNumber('batch_p50_ms');
const ABS_BATCH_P95_MS = thresholdNumber('batch_p95_ms');
if (THRESHOLD_LOCAL_ABS_MS > THRESHOLD_CAP_MS || THRESHOLD_CI_ABS_MS > THRESHOLD_CAP_MS) {
  fail(`abs 阈值不得超过 cap: local=${THRESHOLD_LOCAL_ABS_MS} ci=${THRESHOLD_CI_ABS_MS} cap=${THRESHOLD_CAP_MS}`);
}

function readAbsIncMs(defaultMs) {
  const raw = process.env.PINYIN_IME_DECODE_ABS_INC_MS;
  if (raw === undefined || raw === '') return defaultMs;
  const n = Number(raw);
  if (!Number.isFinite(n) || n <= 0) fail(`PINYIN_IME_DECODE_ABS_INC_MS 非法: ${raw}`);
  if (n > THRESHOLD_CAP_MS) {
    fail(`PINYIN_IME_DECODE_ABS_INC_MS=${n} 超过 cap=${THRESHOLD_CAP_MS}`);
  }
  return n;
}

const gateEnv = process.env.PINYIN_IME_GATE_ENV ||
  (process.env.CI === 'true' ? 'ci' : 'local');
if (gateEnv !== 'local' && gateEnv !== 'ci') fail(`PINYIN_IME_GATE_ENV 非法: ${gateEnv}`);
const defaultAbsMs = gateEnv === 'ci' ? THRESHOLD_CI_ABS_MS : THRESHOLD_LOCAL_ABS_MS;
const absIncMs = readAbsIncMs(defaultAbsMs);
// v0.9.374：这条行是靠哪类阈值判的。快测经 scripts/gate-decode.sh --fast 调用时，
// 该脚本会把 gate-threshold.py 的第 2 字段（ratio/relative/abs）传进来；直接
// `npm run gate:decode` 则只用 env abs，固默认 abs。
const judgeMode = process.env.PINYIN_IME_GATE_JUDGE_MODE || 'abs';
if (!['ratio', 'relative', 'abs'].includes(judgeMode)) {
  fail(`PINYIN_IME_GATE_JUDGE_MODE 非法: ${judgeMode}`);
}
// v0.9.403：run_id 只接受纯数字；本机没有 run 概念，写 `-`。
const runId = /^\d+$/.test((process.env.GITHUB_RUN_ID || '').trim())
  ? process.env.GITHUB_RUN_ID.trim() : '-';
// v0.9.411：run_attempt 只接受 >=1 的整数；本机/旧 CI 没有 attempt，写 `-`。
const rawAttempt = (process.env.GITHUB_RUN_ATTEMPT || '').trim();
const runAttempt = /^\d+$/.test(rawAttempt) && Number(rawAttempt) >= 1 ? rawAttempt : '-';

function readMemTotal() {
  try {
    const line = fs.readFileSync('/proc/meminfo', 'utf8')
      .split('\n').find((l) => l.startsWith('MemTotal:'));
    return line ? line.split(':').slice(1).join(':').trim() : 'unknown';
  } catch (_) {
    return 'unknown';
  }
}

function readLoad1() {
  try {
    return fs.readFileSync('/proc/loadavg', 'utf8').trim().split(/\s+/)[0] || 'unknown';
  } catch (_) {
    return 'unknown';
  }
}

function hostInfo() {
  let cpu = '';
  try {
    const line = fs.readFileSync('/proc/cpuinfo', 'utf8')
      .split('\n').find((l) => l.toLowerCase().startsWith('model name'));
    if (line) cpu = line.split(':').slice(1).join(':').trim();
  } catch (_) {}
  if (!cpu) cpu = (os.cpus()[0] && os.cpus()[0].model) || '';
  const cores = os.cpus().length;
  return { cpu, cores, host: os.hostname() };
}
const host = hostInfo();
const hostFingerprint = `${host.cpu || 'unknown'}|${host.cores}|${readMemTotal()}`;
const startLoad1 = readLoad1();

function timestamp() {
  const d = new Date();
  const off = -d.getTimezoneOffset();
  const sign = off >= 0 ? '+' : '-';
  const pad = (n) => String(Math.floor(Math.abs(n))).padStart(2, '0');
  const local = new Date(d.getTime() + off * 60000)
    .toISOString()
    .replace('Z', '');
  return `${local}${sign}${pad(off / 60)}:${pad(off % 60)}`;
}

function readVersion() {
  try {
    return fs.readFileSync(versionFile, 'utf8').trim() || 'unknown';
  } catch (_) {
    return 'unknown';
  }
}

// 历史表 v0.9.320 起为 15 列，v0.9.370 起补第 16 列 gate；
// 旧 10/13/15 列行补空（15 列的 gate 补 unknown），保持旧行可读。
function ensureHistoryHeader() {
  if (!fs.existsSync(historyFile) || fs.statSync(historyFile).size === 0) {
    fs.mkdirSync(path.dirname(historyFile), { recursive: true });
    fs.writeFileSync(historyFile, HISTORY_HEADER, 'utf8');
    return true;
  }
  const lines = fs.readFileSync(historyFile, 'utf8').split(/\r?\n/);
  if (lines.length && lines[0].includes('load1') && lines[0].includes('gate')
      && lines[0].includes('judge') && lines[0].includes('data')
      && lines[0].includes('run_id') && lines[0].includes('run_attempt')) return true;

  const migrated = [HISTORY_HEADER.trimEnd()];
  for (const line of lines.slice(1)) {
    if (!line) continue;
    const cols = line.split('\t');
    if (cols.length === 6) cols.splice(2, 0, 'ipc');
    if (cols.length === 7) cols.push('-', '0.000', '0.000');
    if (cols.length === 10) cols.push('-', '-', '-');
    if (cols.length === 13) cols.push('-', '-');
    if (cols.length === 14) cols.push('-');
    // 15 列 = 旧 gate-decode.js 写出的行，没有 gate 状态，按 unknown 处理。
    if (cols.length === 15) cols.push('unknown');
    // 16 列 = v0.9.370–v0.9.373 的行，没有判定方式，按 unknown 处理。
    if (cols.length === 16) cols.push('unknown');
    // 17 列 = v0.9.374–v0.9.388 的行，没有数据口径；0.9.388 之前不存在 chroot 行，
    // 但读侧按 host 家族处理 unknown，所以补 unknown 不改任何历史基线。
    if (cols.length === 17) cols.push('unknown');
    // 18 列 = 0.9.389–0.9.402 的行，没有 run 标识；本机/旧 CI 都补 `-`。
    if (cols.length === 18) cols.push('-');
    // 19 列 = 0.9.403–0.9.410 的行，有 run_id、没有重跑 attempt，补 `-`。
    if (cols.length === 19) cols.push('-');
    if (cols.length === 20) migrated.push(cols.join('\t'));
  }
  fs.writeFileSync(historyFile, migrated.join('\n') + '\n', 'utf8');
  return true;
}

function appendHistory(values, marginPct, gateState) {
  if (!ensureHistoryHeader()) return false;
  const row = [
    timestamp(),
    readVersion(),
    'decode-gate',
    values.fastP50.toFixed(3),
    values.fastP95.toFixed(3),
    '0.000',
    '0.000',
    gateEnv,
    absIncMs.toFixed(3),
    marginPct.toFixed(2),
    host.cpu || '-',
    String(host.cores),
    host.host || '-',
    hostFingerprint,
    startLoad1,
    gateState,
    judgeMode,
    dataMode,
    runId,
    runAttempt,
  ].join('\t');
  fs.appendFileSync(historyFile, row + '\n', 'utf8');
  return true;
}

function retestCommand() {
  if (gateEnv === 'ci') {
    return `PINYIN_IME_GATE_ENV=ci PINYIN_IME_DECODE_ABS_INC_MS=${THRESHOLD_CI_ABS_MS.toFixed(1)} npm run --silent gate:decode`;
  }
  return 'npm run --silent gate:decode';
}

// v0.9.377：把「为什么红」显式说出来。此前 absPass 只返回布尔，history 里出现
// p95 3.961 < thr 4.000 却 gate=fail 的行，读表的人无法分辨是比例超了还是被
// batch 绝对预算挡了（本机 batch p50 3.156 > 3.000）。这里按三条预算逐条判，
// 返回首个触发的名字，'' 表示全过。
function absFailReason(v) {
  if (v.batchP50 > ABS_BATCH_P50_MS) return 'batch-p50';
  if (v.batchP95 > ABS_BATCH_P95_MS) return 'batch-p95';
  if (v.fastP95 > absIncMs) return 'fast-p95';
  return '';
}

function absPass(v) {
  // ratio 判定只看 p95；p50 仍输出，但不再单独把整次采样判红。
  return absFailReason(v) === '';
}

// 预算余量：budget/value-1，正值=还有多少余量，负值=已超（该条预算必红）。
function budgetHeadroomPct(budget, value) {
  if (!(value > 0)) return 0;
  return (budget / value - 1) * 100;
}

if (!fs.existsSync(cli)) fail(`找不到 CLI ${cli}`);
if (!lm) fail('找不到 zh_CN.lm');
if (!dict) fail('找不到 sc.dict');

const start = process.hrtime.bigint();
const result = spawnSync(cli, ['--inject-ab', '10', lm, dict, '5'], {
  cwd: root,
  encoding: 'utf8',
  timeout: 60_000,
  maxBuffer: 16 * 1024 * 1024,
});
const dur = Number(process.hrtime.bigint() - start) / 1e9;

if (result.error) fail(result.error.message);
if (result.status !== 0) {
  console.error(result.stderr || result.stdout || '');
  fail(`CLI 退出码 ${result.status}`);
}

const out = result.stdout || '';
const ab = /BATCH-ON-PATH: inject p50 ([\d.]+)ms \| prev p50 ([\d.]+)ms \| delta ([+-]?[\d.]+)%/.exec(out);
const p95 = /BATCH-ON-PATH-P: inject p95 ([\d.]+)ms p99 ([\d.]+)ms \| prev p95 ([\d.]+)ms p99 ([\d.]+)ms/.exec(out);
const diff = /BATCH-ON-PATH-DIFF: mismatch (\d+)\/(\d+) \| top1 (\d+) \| list (\d+) \| preedit (\d+) \| cursor (\d+)/.exec(out);
const fast = /DECODE FASTPATH \| p50 ([\d.]+)ms \| p95 ([\d.]+)ms \| delta ([+-]?[\d.]+)% \| diff (\d+)/.exec(out);
if (!ab || !p95 || !diff || !fast) {
  console.error(out);
  fail('缺少 BATCH-ON-PATH / BATCH-ON-PATH-P / BATCH-ON-PATH-DIFF / DECODE FASTPATH 输出');
}

const values = {
  batchP50: Number(ab[1]),
  batchP95: Number(p95[1]),
  fastP50: Number(fast[1]),
  fastP95: Number(fast[2]),
};
// 诊断专用：只改本次内存中的样本，不写历史；用于验证 GATE DIAG 的
// “abs 3.6 / host p95 3.88”失败形态。正常 CI 不设此环境变量。
// v0.9.370：失败行也落盘后，这个钩子必须显式关闭写入，否则假样本会进
// history（还可能被当 fail 行留痕），污染后续基线。
let diagnosticFake = false;
const fakeP95 = process.env.PINYIN_IME_GATE_DIAG_FAKE_P95;
if (fakeP95 !== undefined && fakeP95 !== '') {
  const n = Number(fakeP95);
  if (!Number.isFinite(n) || n <= 0) fail(`PINYIN_IME_GATE_DIAG_FAKE_P95 非法: ${fakeP95}`);
  values.fastP95 = n;
  diagnosticFake = true;
}
const delta = Number(ab[3]);
const fastDelta = Number(fast[3]);
const fastDiff = Number(fast[4]);
const mismatch = Number(diff[1]);
const total = Number(diff[2]);
const detail = { top1: Number(diff[3]), list: Number(diff[4]), preedit: Number(diff[5]), cursor: Number(diff[6]) };
const detailSum = Object.values(detail).reduce((a, b) => a + b, 0);
const absFail = absFailReason(values);
const absOk = absFail === '';
// 自检：双慢样本必须不通过绝对阈值；否则说明阈值被放得太松。
const dblSlowCaught = !absPass(DBL_SLOW);
const relativeOk = delta <= -85 && fastDelta <= -85 && mismatch === 0 && fastDiff === 0 && detailSum === 0;
const ok = relativeOk && dblSlowCaught && (deferAbs || absOk);
// 整次采样的失败原因：先相对判定，再双慢自检，最后落到具体那条绝对预算。
const failReason = ok ? ''
  : (!relativeOk ? 'relative'
    : (!dblSlowCaught ? 'dblslow'
      : (absFail || 'unknown')));
const marginPct = ((absIncMs - values.fastP95) / absIncMs) * 100;
const marginState = values.fastP95 > absIncMs
  ? 'fail'
  : marginPct >= 10 ? 'ok' : marginPct >= 3 ? 'warn' : 'near';
// 诊断假样本一律不落历史（0.9.370 前靠“失败不写”隐式保证，现在要显式挡）。
const historyEnabled = process.env.PINYIN_IME_GATE_HISTORY !== '0' && !diagnosticFake;
// v0.9.370：失败行默认也落 history 留痕（gate=fail），基线侧按 gate 列剔除；
// PINYIN_IME_HISTORY_FAIL=0 回到“失败不落盘”的旧行为。
const historyFailRecord = process.env.PINYIN_IME_HISTORY_FAIL !== '0';
let historyOk = true;
if (historyEnabled && (ok || historyFailRecord)) {
  historyOk = appendHistory(values, marginPct, ok ? 'ok' : 'fail');
  if (!ok) {
    console.error(`GATE HISTORY | fail row | p95 ${values.fastP95.toFixed(3)} | thr ${absIncMs.toFixed(3)} | margin ${marginPct.toFixed(2)}% | reason ${failReason || 'relative'} | note 只留痕，不进基线`);
  }
} else if (historyEnabled) {
  console.error(`GATE HISTORY | skipped fail | p95 ${values.fastP95.toFixed(3)} | thr ${absIncMs.toFixed(3)} | reason gate fail | kept off by PINYIN_IME_HISTORY_FAIL=0`);
}
const historyLabel = !historyEnabled ? '-' : (ok ? (historyOk ? 'y' : 'n') : (historyFailRecord ? (historyOk ? 'fail' : 'n') : 'skip-fail'));

console.log(out.trim());
console.log(`DECODE GATE | delta ${delta.toFixed(1)}% | cases ${mismatch} | dur ${dur.toFixed(2)}s | ci ${ok ? 'ok' : 'fail'} | reason ${failReason || '-'}`);
console.log(`GATE HOST | cpu ${host.cpu || '-'} | cores ${host.cores} | host ${host.host || '-'}`);
console.log(`DECODE GATE2 | p50 ${values.fastP50.toFixed(3)} | p95 ${values.fastP95.toFixed(3)} | thr ${absOk ? 'pass' : 'fail'} | dblslow ${dblSlowCaught ? 'caught' : 'miss'} | thr ${absIncMs.toFixed(3)}ms`);
console.log(`DECODE FASTPATH | p50 ${values.fastP50.toFixed(3)} | p95 ${values.fastP95.toFixed(3)} | delta ${fastDelta.toFixed(1)}% | diff ${fastDiff} | gate ${ok ? 'ok' : 'fail'} | thr ${absIncMs.toFixed(3)}ms`);
// batch 预算是隐形硬门槛（p50 3.0 / p95 5.0），比 thr 更早把慢机器判红；
// 余量追加在行尾——`gate-stable.sh` 的正则要求 `state … | history y` 相邻，
// 插在中间会让整批采样解析失败（本轮即踩到）。
console.log(`GATE MARGIN | thr ${absIncMs.toFixed(3)} | p95 ${values.fastP95.toFixed(3)} | margin ${marginPct.toFixed(1)}% | state ${marginState} | history ${historyLabel} | batch-p50 ${values.batchP50.toFixed(3)}/${ABS_BATCH_P50_MS.toFixed(3)} (${budgetHeadroomPct(ABS_BATCH_P50_MS, values.batchP50).toFixed(1)}%) | batch-p95 ${values.batchP95.toFixed(3)}/${ABS_BATCH_P95_MS.toFixed(3)} (${budgetHeadroomPct(ABS_BATCH_P95_MS, values.batchP95).toFixed(1)}%)`);
if (marginState === 'warn' || marginState === 'near') {
  console.log(`GATE MARGIN ${marginState.toUpperCase()}: 建议重测基线；RETEST: ${retestCommand()}`);
}
if (historyEnabled && (ok || historyFailRecord) && !historyOk) fail(`无法追加历史 ${historyFile}`);
if (!ok) {
  console.error(`断言失败：relative=${relativeOk} abs=${absOk} dblslow=${dblSlowCaught} ` +
    `fastP50=${values.fastP50} fastP95=${values.fastP95} fastDelta=${fastDelta}% fastDiff=${fastDiff} ` +
    `delta=${delta}% mismatch=${mismatch}/${total} detail=${JSON.stringify(detail)} thr=${absIncMs}`);
}
process.exit(ok ? 0 : 1);
