#!/usr/bin/env node
// v0.9.297：decode-ab CI 门禁。跑缩减版 10 句（100 次 A/B），
// 断言 batch 相对逐键至少快 85%，且候选/preedit/光标 0 差异。
'use strict';

const { spawnSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const root = path.resolve(__dirname, '..', '..');
const cli = process.env.PINYIN_IME_CLI || path.join(root, 'cpp/build/pinyin_ime_cli');
const candidates = [
  process.env.PINYIN_IME_LM,
  '/usr/share/libime/zh_CN.lm',
  '/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm',
].filter(Boolean);
const dicts = [
  process.env.PINYIN_IME_DICT,
  '/usr/share/libime/sc.dict',
  '/usr/lib/x86_64-linux-gnu/libime/sc.dict',
].filter(Boolean);
const pick = (list) => list.find((p) => fs.existsSync(p));
const lm = pick(candidates);
const dict = pick(dicts);

function fail(msg) {
  console.error(`DECODE GATE FAIL: ${msg}`);
  process.exit(1);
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
const diff = /BATCH-ON-PATH-DIFF: mismatch (\d+)\/(\d+) \| top1 (\d+) \| list (\d+) \| preedit (\d+) \| cursor (\d+)/.exec(out);
if (!ab || !diff) {
  console.error(out);
  fail('缺少 BATCH-ON-PATH / BATCH-ON-PATH-DIFF 输出');
}

const delta = Number(ab[3]);
const mismatch = Number(diff[1]);
const total = Number(diff[2]);
const detail = { top1: Number(diff[3]), list: Number(diff[4]), preedit: Number(diff[5]), cursor: Number(diff[6]) };
const detailSum = Object.values(detail).reduce((a, b) => a + b, 0);
const ok = delta <= -85 && mismatch === 0 && detailSum === 0;

console.log(out.trim());
console.log(`DECODE GATE | delta ${delta.toFixed(1)}% | cases ${mismatch} | dur ${dur.toFixed(2)}s | ci ${ok ? 'ok' : 'fail'}`);
if (!ok) {
  console.error(`断言失败：delta=${delta}%（要求 <= -85），mismatch=${mismatch}/${total}，detail=${JSON.stringify(detail)}`);
}
process.exit(ok ? 0 : 1);
