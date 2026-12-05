#!/usr/bin/env node
// preflight-summary.js — 把 preflight.sh --json 的结果渲染成 GitHub Step Summary 表格。
// 用法: node .github/scripts/preflight-summary.js <preflight.json>
// 输出: Markdown 表格（步骤 / 结果 / 秒数，最后一行 Total）；解析失败时输出警告并退出 1。

"use strict";

const fs = require("fs");

function fail(message) {
  console.log("### Preflight summary");
  console.log("");
  console.log(`⚠️ preflight JSON 解析失败：${message}`);
  process.exitCode = 1;
}

const file = process.argv[2];
if (!file) {
  fail("缺少 JSON 文件参数");
  process.exit();
}

let data;
try {
  data = JSON.parse(fs.readFileSync(file, "utf8"));
} catch (error) {
  fail(error.message);
  process.exit();
}

if (!data || typeof data !== "object" || !Array.isArray(data.steps)) {
  fail("JSON 缺少 steps 数组");
  process.exit();
}

const rows = [];
for (const step of data.steps) {
  const name = String(step && step.name ? step.name : "<unknown>");
  const seconds = Number.isFinite(step && step.seconds) ? step.seconds : 0;
  let result = "❌ FAIL";
  if (step && step.skipped) {
    result = "⏭️ SKIP";
  } else if (step && step.ok) {
    result = "✅ OK";
  }
  rows.push(`| \`${name.replace(/\|/g, "\\|")}\` | ${result} | ${seconds} |`);
}

const totalSeconds = Number.isFinite(data.total_seconds) ? data.total_seconds : 0;
const totalResult = data.ok ? "✅ OK" : "❌ FAIL";

console.log("### Preflight summary");
console.log("");
console.log("| 步骤 | 结果 | 秒数 |");
console.log("|---|---|---:|");
for (const row of rows) {
  console.log(row);
}
console.log(`| **Total** | **${totalResult}** | **${totalSeconds}** |`);

if (!data.ok && data.failed_step) {
  console.log("");
  console.log(`失败步骤：\`${data.failed_step}\``);
  const tail = Array.isArray(data.failed_step_tail)
    ? data.failed_step_tail.map((line) => String(line)).slice(-20)
    : [];
  if (tail.length > 0) {
    console.log("");
    console.log("失败步骤输出（末尾 20 行）：");
    console.log("````text");
    for (const line of tail) {
      console.log(line);
    }
    console.log("````");
  }
}
