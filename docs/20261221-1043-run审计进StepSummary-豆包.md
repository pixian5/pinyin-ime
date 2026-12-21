# run 审计进 Step Summary，`--status` 也能出 JSON（0.9.532）

## 动机

0.9.528 让 Step Summary 会写「最近一次红」那一行。但红跑页面上还缺一件同样重要的事：
**这次红是不是「第一次」**。`attempts 156 / attempt-red 32 / runs 151 / run-red 27 / superseded 3`
这组数字能立刻回答「是偶发一红，还是这几天一直在红」「a1 红后 a2 有没有救回来」。

以前这组数字只在开工快照的 `GATE STATUS RUNS` 行里，Step Summary（给远程看 run 页面的人）看不到；
而 `gate-run-audit.py --status` 与 `--json` 互斥，想拿结构化数据只能正则切那行文本。

## 改动一：`--status --json`

```console
$ python3 scripts/gate-run-audit.py --env ci --status --json
{"attempt_red": 32, "attempts": 156, "data": "host", "env": "ci", "gap": 600,
 "last": {"age_h": 7.7, "attempt": "2", "end": "2026-12-20T19:03:22+00:00", "run_id": "50664492995",
          "tag": "50664492995 a2 ok", "verdict": "ok", "version": "0.9.508"},
 "last_red": {"age_h": 71.6, "attempt": "1", "end": "2026-12-18T03:05:27+00:00", "run_id": "50213532392",
              "tag": "50213532392 a1 red", "verdict": "red", "version": "0.9.498"},
 "run_red": 27, "runs": 151, "since": null, "superseded": 3}
```

- `last` / `last_red` 保留 `run_id` / `attempt` / `verdict` / `version` / `end`，并把 `age_h` 给成**数值**（`null` 表示解析不了），不给人读字符串 `7.7h`。
- 无红时 `last_red` 为 `null`（人读行仍写 `last-red - ver - age -`）。
- 原来的互斥校验删掉；`--status --host-streaks` 的互斥保留（单行快照不许被多行污染）。

## 改动二：Step Summary 增补一行

```markdown
- run 审计：`attempts 156 / attempt-red 32 / runs 151 / run-red 27 / superseded 3`；最近 run `50664492995 a2 ok`（7.7h 前），最近红 `50213532392 a1 red`（71.6h 前）
```

「最近 run」与「最近红」并列是刻意的：只看最近红会以为「11 小时前刚红过」，只看最近 run
会以为「一切正常」，两者一起看才知道「最近一次绿了，但历史上 27 次 run 红里最新那条是 71.6 小时前的」。

## 踩坑

内嵌 python 里把反引号写成 `\``（shell 时代的习惯），结果 Step Summary 里出现字面反斜杠。
单引号 heredoc 里 python 代码**不需要转义反引号**，也不需要 `\"`——直接写字符、字符串用单引号或
`%` 格式化。`SyntaxWarning: invalid escape sequence '\`'` 就是提示，看到就要停下来改。

## 验证

- `GATE_RUN_AUDIT_TEST 36/36`（+4：`--status --json` 字段、`last` 的类型与内容、全绿时 `last_red is None`、人读行仍是单行且格式不变）；`EXPECTED_CHECKS` 32→36。
- `CI_RED_SUMMARY_TEST 9/9`（+2：有红时带 run 审计行、夹具下 `run-red 0 / superseded 1` 证明跟着 `HISTORY` 走）。
- `ci_static.sh` +3 守卫；人读 `RUN AUDIT STATUS` 行与 0.9.531 逐字一致。

## 遗留

`ci.yml` 接线仍等带 `workflow` scope 的 PAT。
