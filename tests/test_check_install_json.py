"""守 `--check-install --json` 的机器可读契约（v0.9.567）。

装机脚本（Ansible/云初始化）需要 `| jq .result` 这种稳定字段，而不是人读的 `DOCTOR |` 行。
这里断言：单行 JSON、字段齐全、exit 与真实退出码一致、文本模式仍保持 `DOCTOR |` 行。
无可用 CLI 时跳过（宿主默认会走 /tmp 的 wrapper）。
"""
import json
import os
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CANDIDATES = [
    os.environ.get("PINYIN_IME_CLI", ""),
    "/tmp/pinyin_ime_cli.sh",
    str(ROOT / "cpp" / "build" / "pinyin_ime_cli"),
]


def find_cli():
    for c in CANDIDATES:
        if c and Path(c).exists() and os.access(c, os.X_OK):
            return c
    return None


CLI = find_cli()


@unittest.skipIf(CLI is None, "无可用 CLI（先跑 scripts/rebuild_gate_cli.sh）")
class CheckInstallJsonTest(unittest.TestCase):
    def _run(self, *args):
        p = subprocess.run([CLI, "--check-install", *args], capture_output=True, text=True)
        return p

    def test_json_is_single_line_and_parsable(self):
        p = self._run("--json")
        body = p.stdout.strip()
        self.assertEqual(len(body.splitlines()), 1, f"--json 应单行输出，实际 {len(body.splitlines())} 行")
        doc = json.loads(body)
        for key in ("result", "exit", "reasons", "items"):
            self.assertIn(key, doc)
        self.assertIn(doc["result"], ("ok", "warn"))
        self.assertEqual(doc["exit"], p.returncode, "JSON 里的 exit 必须等于真实退出码")

    def test_items_cover_core_probes(self):
        # v0.9.579：核心 5 项 + 2 项可选件（font / user_dict.py）。
        # v0.9.583：再加 font_match（fontconfig 是否真认出随包字体）。
        # 可选件不进 warns、不影响退出码，但必须出现在 items 里，否则装机后无从确认。
        doc = json.loads(self._run("--json").stdout)
        names = [it["item"] for it in doc["items"]]
        for want in ("lm", "dict", "addon", "lexicon.txt", "char_trigram.bin",
                     "font", "font_match", "user_dict.py"):
            self.assertIn(want, names)
        for it in doc["items"]:
            self.assertIn("path", it)
            self.assertIsInstance(it["exists"], bool)
            self.assertIn("hint", it)

    def test_warn_items_carry_hint(self):
        doc = json.loads(self._run("--json").stdout)
        for it in doc["items"]:
            if it["reason"]:
                self.assertTrue(it["hint"], f"{it['item']} 有 reason 但 hint 为空")
        reasons = {it["reason"] for it in doc["items"] if it["reason"]}
        self.assertEqual(reasons - set(doc["reasons"]), set(), "items 里的 reason 必须进顶层 reasons")

    def test_text_mode_keeps_doctor_lines(self):
        p = self._run()
        self.assertIn("DOCTOR | RESULT", p.stdout)
        self.assertNotIn("{", p.stdout.split("DOCTOR")[0], "文本模式不应输出 JSON")


if __name__ == "__main__":
    unittest.main()
