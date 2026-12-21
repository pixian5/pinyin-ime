"""守 --check-install 的「原因词 ↔ 修法提示」一致性（v0.9.566）。

背景：0.9.564 的自检只会输出 `RESULT warn data-old,addon-missing`，用户不知道下一步做什么；
0.9.566 给每个原因词补一行 `HINT | <code>: <该做什么>`。这里防止以后新增 warn 却忘了写文案。
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
H = ROOT / "cpp" / "data_fingerprint.h"
CLI = ROOT / "cpp" / "pinyin_ime_cli.cpp"


class CheckInstallHintsTest(unittest.TestCase):
    def setUp(self):
        self.h = H.read_text(encoding="utf-8")
        self.cli = CLI.read_text(encoding="utf-8")

    def _hint_branches(self):
        """install_hint() 里 `reason == "xxx"` 的分支名。"""
        m = re.search(r"inline std::string install_hint\(.*?\n\}\n", self.h, re.S)
        self.assertIsNotNone(m, "data_fingerprint.h 里找不到 install_hint()")
        return set(re.findall(r'reason == "([a-z-]+)"', m.group(0)))

    def _cli_block(self):
        start = self.cli.index("if (checkInstallMode)")
        # 0.9.567 起块尾是 JSON/文本两分支后统一 return exitCode;
        end = self.cli.index("const int exitCode", start)
        return self.cli[start:end]

    def _cli_reasons(self):
        """--check-install 块里出现的「原因词」字面量（形如 data-old / addon-missing）。

        不绑定具体调用形式（0.9.564 是 emplace_back，0.9.567 是 push_item / push_back），
        只按形状匹配：整串为 ASCII 小写单词加连字符。`not-found（…）` 因含中文不会误命中。
        """
        block = self._cli_block()
        # v0.9.594：0.9.590 把 share dir 三级解析内联进了 --check-install 块，
        # 于是块里多了 how = "lm-path" / "env" / "default" 这类**目录来源标注**。
        # 它们不是 warn 原因词，不该要求配修法提示（此前误判成「lm-path 没写提示」）。
        # 两种形态都要排掉：`how = "lm-path"`（赋值）与 `shareHow == "lm-path"`（比较）
        how_vals = set(re.findall(r'(?:share)?[Hh]ow\s*={1,2}\s*"([a-z-]+)"', block))
        found = set()
        for lit in re.findall(r'"([^"\\]*)"', block):
            if re.fullmatch(r"[a-z]+(?:-[a-z]+)+", lit):
                found.add(lit)
        return found - how_vals

    def test_every_reason_has_hint(self):
        reasons = self._cli_reasons()
        self.assertTrue(reasons, "--check-install 里没解析到任何原因词（正则失效？）")
        missing = sorted(reasons - self._hint_branches())
        self.assertEqual(missing, [], f"这些原因词没有修法提示：{missing}")

    def test_hints_are_actionable(self):
        for code in self._hint_branches():
            self.assertGreaterEqual(code.count("-") + 1, 1)
        # 每条提示都要给出具体动作，而不是「请检查」这种空话
        # 多行 C++ 字符串字面量会被拆成多段，这里把 `return "…" "…";` 整段拼起来再判断
        for m in re.finditer(r'reason == "([a-z-]+)"\)\n\s*return ((?:"(?:[^"\\]|\\.)*"\s*)+);', self.h):
            code = m.group(1)
            text = "".join(re.findall(r'"((?:[^"\\]|\\.)*)"', m.group(2)))
            self.assertGreater(len(text), 20, f"{code} 的提示过短：{text!r}")
            self.assertTrue(
                any(k in text for k in ("安装", "复制", "升级", "reinstall", "复制到", "指向")),
                f"{code} 的提示没有给动作：{text!r}",
            )

    def test_cli_prints_hint_lines(self):
        self.assertIn('std::cout << "HINT | "', self.cli)
        self.assertIn("pinyin_ime::install_hint(", self.cli)


if __name__ == "__main__":
    unittest.main()
