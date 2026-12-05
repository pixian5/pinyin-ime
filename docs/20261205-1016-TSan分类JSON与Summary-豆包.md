# TSan 分类 --json 与 run Summary（0.9.274）

## 1. 目标

在 0.9.273 的只读分类器上增加两件事：

1. `--json`：给自动化读取单行 JSON，不改变默认文本输出；
2. workflow 诊断 step 把同一份文本同时追加到 `$GITHUB_STEP_SUMMARY`，让判定显示在
   GitHub Actions run 页面 Summary。

仍然只判定、不掩盖：诊断 step `if: failure()`、固定 exit 0，不加 retry /
`continue-on-error`，不改变 job 成败。

## 2. `--json` 契约

用法：

```bash
python3 scripts/classify_tsan_fail.py --json <log-file>
```

单行 JSON 字段：

- `verdict`：`KNOWN-TSAN-SEGV` 或 `UNKNOWN-FAILURE`
- `hits`：三项布尔，键为 `rc=66`、`~PinyinIMEEngine`、`libIMECore`
- `log`：传入的日志路径
- `doc`：仅 `KNOWN` 时出现，值为处置口径文档路径

两种结论均 exit 0。不传 `--json` 时保持原有文本输出不变。

## 3. Workflow 改动

benchmark step 仍先落日志（0.9.273 已加）：

```yaml
      - name: Benchmark and baseline gate
        run: |
          set -o pipefail
          bash scripts/ci_build.sh benchmark-only 2>&1 | tee "$RUNNER_TEMP/benchmark-gate.log"
```

诊断 step 改为把脚本输出包装成 Markdown，并同时写到 job log 与 STEP_SUMMARY：

```yaml
      - name: Classify TSan failure (diagnostic only)
        if: failure()
        run: |
          set -o pipefail
          {
            echo "### TSan failure classification"
            echo
            echo '```text'
            python3 scripts/classify_tsan_fail.py "$RUNNER_TEMP/benchmark-gate.log"
            echo '```'
          } | tee -a "$GITHUB_STEP_SUMMARY"
```

- `tee -a` 追加，不覆盖 Summary 中已有内容；
- 脚本 exit 0，因此诊断 step 成功；job 仍因前一步失败保持红色；
- 没有 `retry`、`continue-on-error` 或吞退出码。

## 4. 本地验证

### 4.1 `--json`：真实 0.9.270 失败日志

```json
{"verdict":"KNOWN-TSAN-SEGV","hits":{"rc=66":true,"~PinyinIMEEngine":true,"libIMECore":true},"log":"/tmp/build-eval-47439708808.log","doc":"docs/20261205-0705-TSan退出SEGV处置口径-豆包.md"}
```

`REAL_JSON_EXIT=0`。

### 4.2 `--json`：rc=1 假日志

```json
{"verdict":"UNKNOWN-FAILURE","hits":{"rc=66":false,"~PinyinIMEEngine":true,"libIMECore":true},"log":"/tmp/fake-tsan-rc1.log"}
```

`FAKE_JSON_EXIT=0`；`doc` 字段按契约不出现。

### 4.3 默认文本输出未变

真实日志仍为：

```text
VERDICT: KNOWN-TSAN-SEGV
DOC: docs/20261205-0705-TSan退出SEGV处置口径-豆包.md
```

假日志仍为：

```text
VERDICT: UNKNOWN-FAILURE
HIT rc=66: no
HIT ~PinyinIMEEngine: yes
HIT libIMECore: yes
```

### 4.4 Summary Markdown

真实日志追加到 STEP_SUMMARY 的最终内容：

````markdown
### TSan failure classification

```text
VERDICT: KNOWN-TSAN-SEGV
DOC: docs/20261205-0705-TSan退出SEGV处置口径-豆包.md
```
````

（外层代码块仅作文档展示，实际 Summary 文件为上述 Markdown 原文。）

## 5. 边界

- 本版只加 `--json`、Summary 展示与文档；产品代码未改。
- 分类器仍是诊断器：KNOWN 不改变 CI 红色状态，不自动放行。
- 换栈、换 rc、本地复现、产品 diff 非空等仍按
  `docs/20261205-0705-TSan退出SEGV处置口径-豆包.md` 升级真问题。
- 版本 `0.9.274`。
