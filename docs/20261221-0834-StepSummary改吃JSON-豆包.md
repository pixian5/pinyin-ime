# Step Summary 改吃 `--latest --json`（0.9.528）

## 为什么改

0.9.526 的 `ci-red-summary.sh` 用 `sed` 从人读文案里抠信息：

```bash
SUP_N="$(printf '%s' "$LINE" | sed -n 's/.*| superseded_n \([0-9][0-9]*\).*/\1/p')"
if [ "$LINE" = "ABS RED | latest | none | red 0" ]; then
```

两处脆：

1. **文案里带括号与空格**——`host pctl 100 (n 72)`、`superseded 1 (506…→2 green)`。
   只要字段顺序或分隔符调整，正则就静默取到错值（不报错，只是数字不对，最难发现）。
2. **精确等式比对 `none`**——0.9.527 让「判 none 但仍带 superseded」成为合法输出
   （当天的红被重跑救回，这种情况很常见）。此时那行变成
   `ABS RED | latest | none | red 0 | superseded 1 (…) | superseded_n 1`，
   `[ "$LINE" = "ABS RED | latest | none | red 0" ]` 直接不成立 → **Step Summary 里「无红」这句话消失**，
   只剩一条写着 `none | red 0 | superseded…` 的代码块，读的人反而要自己解读。

## 改法

```bash
JSON="$(PYTHONPATH=scripts python3 scripts/abs-red-report.py --history "$HISTORY" --env "$ENV_NAME" \
  --latest --json 2>/dev/null | grep -m1 '^{' || true)"
printf '%s' "$JSON" | python3 -c '…按 verdict 渲染 markdown…'
```

- 按 `verdict == "none"` 分流，「无红」「窗口内曾有 N 次红被更晚全绿 attempt 覆盖」两种文案都由字段驱动。
- 有红时按固定字段拼一行：`key | host | p95 | thr | pctl (n) | tag | age | stale | rows | verdict`。
- `age_h`/`stale` 为 `null` 时写 `unknown`（不写 `0.0h`——0 会被读成「刚刚又红了」）。
- 内嵌 python 任何异常都只打一行「取证失败」，`|| echo` 再兜一层；退出码仍恒 0。

## 真表效果

```console
$ HISTORY=bench/perf-history.tsv bash scripts/ci-red-summary.sh
### 最近一次红（abs 口径）

- `49736222036:1 | AMD EPYC 7763 64-Core Processor / 4c / runnervmdxvd2 | p95 4.417 | thr 4.000 | pctl 100 (n 72) | regression | age 113.8h | stale y | rows 4 | verdict regression`
- 已跳过 1 条被后续全绿 attempt 覆盖的红：`50664492995:1→a2 绿`
```

## 验证

- `CI_RED_SUMMARY_TEST 7/7`（+2：全被覆盖仍明说无红、说清跳过条数）。新夹具带 `run_id`/`run_attempt` 两列。
- `ci_static.sh` +5 守卫：`--latest` 有 JSON、全覆盖不冒充最近一次红、`--json` 只配 `--latest`、summary 改吃 JSON、无红且被覆盖仍明说无红。
- 壳层引号踩坑：单引号 heredoc 里的 python 不能再写 `\"`，否则 `SyntaxError: unexpected character after line continuation character`；统一用 `%` 格式化 + `["key"]` 访问，`bash -n` 先过一遍。

## 遗留

`ci.yml` 那 4 行接线仍等带 `workflow` scope 的 PAT（硬阻断）。
