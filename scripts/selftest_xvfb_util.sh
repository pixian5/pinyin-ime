#!/bin/bash
# v0.9.631 一次性自测：xvfb_util.start_xvfb 在「目标号已被占」时必须换号成功。
# 用法（host）：sudo -n unshare -m bash -c "mount --rbind /proc <chroot>/proc; chroot <chroot> bash /src347/scripts/selftest_xvfb_util.sh"
set -uo pipefail
cd /src347
mkdir -p /tmp/xvtest
# 先占一个号（模拟死 socket / 抽象 socket / 锁都查不出来但 Xvfb 起不来的情形）
Xvfb :90 -screen 0 800x600x24 >/tmp/xvtest/occupy.log 2>&1 &
OCC=$!
sleep 2
python3 - <<'PY'
import os, sys
sys.path.insert(0, "scripts")
import xvfb_util as X
env = dict(os.environ)
print("find_display ->", X.find_display())
proc, num = X.start_xvfb(env, "/tmp/xvtest", start_at=90)
print("SELFTEST | start_xvfb 从 :90 起换到", num, "env.DISPLAY =", env["DISPLAY"])
assert num != 90, "占着的号不该被复用"
assert env["DISPLAY"] == f":{num}"
from pathlib import Path
assert Path(f"/tmp/.X11-unix/X{num}").exists()
# 失败路径：连试 1 个号，且该号已被占 -> 必须抛错并带出 Xvfb 最后一行
try:
    X.start_xvfb(dict(os.environ), "/tmp/xvtest", start_at=90, tries=1)
except RuntimeError as e:
    print("SELFTEST | 失败路径 OK:", str(e)[:120])
else:
    raise SystemExit("SELFTEST FAIL: 占用号居然启动成功")
proc.terminate()
PY
RC=$?
kill "$OCC" 2>/dev/null
sleep 1
[ "$RC" -eq 0 ] && echo "SELFTEST XVFB UTIL OK" || echo "SELFTEST XVFB UTIL FAIL"
exit "$RC"
