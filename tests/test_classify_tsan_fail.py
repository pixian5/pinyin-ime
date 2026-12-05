"""TSan 失败分类器的黑盒回归测试。

用 subprocess 调脚本本体，不 import 内部函数；日志写入独立临时目录。
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPT = REPO_ROOT / "scripts" / "classify_tsan_fail.py"
FIXTURES = REPO_ROOT / "tests" / "fixtures"

# 0.9.270 CI run 47439708808 的真实栈摘要。
REAL_09270_LOG = """\
ThreadSanitizer:DEADLYSIGNAL
==3443==ERROR: ThreadSanitizer: SEGV on unknown address 0x000000000018 (pc 0x7f3ba7db83f4)
==3443==The signal is caused by a READ memory access.
    #0 <null> <null> (libIMECore.so.0+0x4f3f4)
    #1 fcitx::ConnectableObject::_unregisterSignal(...)
    #2 libime::TrieDictionary::~TrieDictionary()
    #7 fcitx::PinyinIMEEngine::~PinyinIMEEngine() fcitx5-addon/pinyinime.cpp:1975
TSan 并发门禁失败 ❌ rc=66
"""

RC1_WITH_STACK_LOG = """\
ThreadSanitizer:DEADLYSIGNAL
==3444==ERROR: ThreadSanitizer: SEGV on unknown address 0x000000000018
    #0 <null> <null> (libIMECore.so.0+0x4f3f4)
    #7 fcitx::PinyinIMEEngine::~PinyinIMEEngine() fcitx5-addon/pinyinime.cpp:1975
TSan 并发门禁失败 ❌ rc=1
"""

# 0.9.277 负向真实日志摘要：CI run 45961525896，apt 源 403，未进入 TSan。
NON_SEGV_APT_LOG = """\
##[group]Run sudo apt-get update
sudo apt-get install -y --no-install-recommends build-deps
Err:6 https://packages.microsoft.com/ubuntu/24.04/prod noble InRelease
  403  Forbidden [IP: 13.107.246.40 443]
E: Failed to fetch https://packages.microsoft.com/ubuntu/24.04/prod/dists/noble/InRelease  403  Forbidden [IP: 13.107.246.40 443]
E: The repository 'https://packages.microsoft.com/ubuntu/24.04/prod noble InRelease' is no longer signed.
##[error]Process completed with exit code 100.
"""

# 0.9.301 CI attempt 1：同一析构点但为 TSan allocator free-array CHECK，
# 不是 DEADLYSIGNAL/SEGV 0x18，不能被当成已知 SEGV。
ALLOC_CHECK_LOG = """\
ThreadSanitizer: CHECK failed: sanitizer_allocator_primary64.h:744 "((new_mapped_free_array)) <= ((kFreeArraySize))" (0x80010000, 0x80000000) (tid=3832)
    #0 __tsan::CheckUnwind()
    #8 __tsan::user_free(...)
    #10 <null> (libIMEPinyin.so.0+0x5380f)
    #11 fcitx::ConnectableObject::_unregisterSignal(...)
    #12 libime::PinyinIME::~PinyinIME()
    #16 fcitx::PinyinIMEEngine::~PinyinIMEEngine() fcitx5-addon/pinyinime.cpp:1975
TSan 并发门禁失败 ❌ rc=66
"""

# 只保留 ~PinyinIMEEngine，删掉 rc=66 与 libIMECore：AND 判据下必须 UNKNOWN。
ONLY_ENGINE_NO_RC_LOG = """\
ThreadSanitizer:DEADLYSIGNAL
==3445==ERROR: ThreadSanitizer: SEGV on unknown address 0x000000000018
    #7 fcitx::PinyinIMEEngine::~PinyinIMEEngine() fcitx5-addon/pinyinime.cpp:1975
TSan 并发门禁失败 ❌
"""


class TestClassifyTsanFail(unittest.TestCase):
    def _run_json(self, log_text: str) -> tuple[int, dict, str, Path]:
        """用临时目录写日志，跑 `--json`，返回 rc / JSON / stdout / 日志路径。"""
        with tempfile.TemporaryDirectory() as tmp_path:
            log_path = Path(tmp_path) / "ci.log"
            log_path.write_text(log_text, encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(SCRIPT), "--json", str(log_path)],
                cwd=REPO_ROOT,
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            return proc.returncode, json.loads(proc.stdout), proc.stdout, log_path

    def test_known_real_09270_log(self) -> None:
        rc, data, stdout, log_path = self._run_json(REAL_09270_LOG)
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "KNOWN-TSAN-SEGV")
        self.assertEqual(
            data["hits"],
            {"rc=66": True, "~PinyinIMEEngine": True, "libIMECore": True},
        )
        self.assertIn("doc", data)
        self.assertEqual(data["doc"], "docs/20261205-0705-TSan退出SEGV处置口径-豆包.md")
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_for_allocator_check_at_same_teardown(self) -> None:
        rc, data, stdout, log_path = self._run_json(ALLOC_CHECK_LOG)
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "UNKNOWN-FAILURE")
        self.assertEqual(
            data["hits"],
            {"rc=66": True, "~PinyinIMEEngine": True, "libIMECore": False},
        )
        self.assertNotIn("doc", data)
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_when_rc_is_one_even_with_stack(self) -> None:
        rc, data, stdout, log_path = self._run_json(RC1_WITH_STACK_LOG)
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "UNKNOWN-FAILURE")
        self.assertFalse(data["hits"]["rc=66"])
        self.assertTrue(data["hits"]["~PinyinIMEEngine"])
        self.assertTrue(data["hits"]["libIMECore"])
        self.assertNotIn("doc", data)
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_for_non_segv_apt_failure(self) -> None:
        rc, data, stdout, log_path = self._run_json(NON_SEGV_APT_LOG)
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "UNKNOWN-FAILURE")
        self.assertEqual(
            data["hits"],
            {"rc=66": False, "~PinyinIMEEngine": False, "libIMECore": False},
        )
        self.assertNotIn("doc", data)
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_when_only_engine_hit_and_rc_missing(self) -> None:
        rc, data, stdout, log_path = self._run_json(ONLY_ENGINE_NO_RC_LOG)
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "UNKNOWN-FAILURE")
        self.assertEqual(
            data["hits"],
            {"rc=66": False, "~PinyinIMEEngine": True, "libIMECore": False},
        )
        self.assertNotIn("doc", data)
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_rc7_without_any_hit(self) -> None:
        fixture = FIXTURES / "tsan_unknown_rc7.log"
        rc, data, stdout, log_path = self._run_json(
            fixture.read_text(encoding="utf-8")
        )
        self.assertEqual(rc, 0)
        self.assertEqual(len(stdout.strip().splitlines()), 1)
        self.assertEqual(data["verdict"], "UNKNOWN")
        self.assertEqual(data["rc"], 7)
        self.assertEqual(len(data["tail"]), 20)
        self.assertEqual(data["tail"][0], "line-05")
        self.assertEqual(data["tail"][-1], "rc=7")
        self.assertEqual(
            data["hits"],
            {"rc=66": False, "~PinyinIMEEngine": False, "libIMECore": False},
        )
        self.assertNotIn("doc", data)
        self.assertEqual(data["log"], str(log_path))

    def test_unknown_for_empty_or_unrelated_log(self) -> None:
        for label, text in (("empty", ""), ("unrelated", "build ok\nall tests passed\n")):
            with self.subTest(label=label):
                rc, data, stdout, log_path = self._run_json(text)
                self.assertEqual(rc, 0)
                self.assertEqual(len(stdout.strip().splitlines()), 1)
                self.assertEqual(data["verdict"], "UNKNOWN-FAILURE")
                self.assertEqual(
                    data["hits"],
                    {"rc=66": False, "~PinyinIMEEngine": False, "libIMECore": False},
                )
                self.assertNotIn("doc", data)
                self.assertEqual(data["log"], str(log_path))


if __name__ == "__main__":
    unittest.main()
