"""tests/test_quality_libime_paths.py —— libime 数据路径候选（v0.9.561）

为什么测：quality_check 原实现把 lm 路径硬编码成 x86_64 multiarch，
换到 aarch64 / openEuler(/usr/lib64) 就取不到 md5，data_state 变 unknown，
门禁「静默不校验口径」却仍然绿。这里锁住候选顺序与回退行为。
"""
import importlib.util
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location("quality_check", REPO / "scripts/quality_check.py")
qc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(qc)


class TestPickExisting(unittest.TestCase):
    def _touch(self, root: Path, rel: str) -> None:
        p = root / rel.lstrip("/")
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("x", encoding="utf-8")

    def test_prefers_x86_64_when_present(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self._touch(root, "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm")
            self._touch(root, "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm")
            self.assertEqual(
                qc.pick_existing(root, qc.LIBIME_LM_CANDIDATES),
                "/usr/lib/x86_64-linux-gnu/libime/zh_CN.lm",
            )

    def test_falls_back_to_aarch64(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self._touch(root, "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm")
            self.assertEqual(
                qc.pick_existing(root, qc.LIBIME_LM_CANDIDATES),
                "/usr/lib/aarch64-linux-gnu/libime/zh_CN.lm",
            )

    def test_falls_back_to_lib64_and_share(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self._touch(root, "/usr/lib64/libime/zh_CN.lm")
            self.assertEqual(
                qc.pick_existing(root, qc.LIBIME_LM_CANDIDATES), "/usr/lib64/libime/zh_CN.lm"
            )
            root2 = Path(d) / "b"
            self._touch(root2, "/usr/share/libime/sc.lm")
            self.assertEqual(
                qc.pick_existing(root2, qc.LIBIME_LM_CANDIDATES), "/usr/share/libime/sc.lm"
            )

    def test_returns_empty_when_missing(self):
        with tempfile.TemporaryDirectory() as d:
            self.assertEqual(qc.pick_existing(Path(d), qc.LIBIME_LM_CANDIDATES), "")
            self.assertEqual(qc.pick_existing(Path(d), qc.LIBIME_DICT_CANDIDATES), "")

    def test_dict_candidates_cover_multiarch(self):
        # dict 在 Debian 系在 /usr/share，但 multiarch 目录里也可能有，两边都要能选到
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            self._touch(root, "/usr/lib/aarch64-linux-gnu/libime/sc.dict")
            self.assertEqual(
                qc.pick_existing(root, qc.LIBIME_DICT_CANDIDATES),
                "/usr/lib/aarch64-linux-gnu/libime/sc.dict",
            )


if __name__ == "__main__":
    unittest.main()
