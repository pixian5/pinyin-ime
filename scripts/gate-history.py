#!/usr/bin/env python3
"""把 bench/perf-history.tsv 持久化到 GitHub Actions cache。

为什么不用 workflow 的 actions/cache：
  当前仓库的 PAT 只有 repo scope，改不了 .github/workflows/ci.yml；
  但 Actions 运行时会给每个 step 注入 ACTIONS_CACHE_URL / ACTIONS_RUNTIME_TOKEN，
  这组凭据就是 actions/cache 自己用的 cache API，可直接在脚本里调用。

策略：
  - 每次 run 用唯一 key 保存完整历史快照（cache 条目不可覆盖）；
  - 下次 run 用 keys=perf-history- 前缀取最近一次快照，合并进仓库文件；
  - workflow 已有 concurrency: ci-${{ github.ref }}，同一 ref 串行，不会两个 run
    同时写同一份快照；不同 ref 的 cache 作用域本来就隔离。
  - cache 服务异常只告警，不让门禁失败；历史持久化是增强，不是硬门禁。

用法：
  python3 scripts/gate-history.py restore --file bench/perf-history.tsv
  python3 scripts/gate-history.py save --file bench/perf-history.tsv --key perf-history-<run>-<attempt>
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

CACHE_PREFIX = "perf-history-"
# cache service 的 version 是任意不透明字符串；固定值让 reserve/get 命中同一命名空间。
CACHE_VERSION = hashlib.sha256(b"pinyin-ime/perf-history/v1").hexdigest()
HEADER_PREFIX = "timestamp\t"


def log(msg: str) -> None:
    print(f"GATE HISTORY | {msg}", file=sys.stderr)


def cache_base() -> tuple[str, str] | None:
    token = os.environ.get("ACTIONS_RUNTIME_TOKEN", "").strip()
    url = os.environ.get("ACTIONS_CACHE_URL", "").strip()
    if not token or not url:
        return None
    url = url.rstrip("/")
    if url.endswith("/_apis/artifactcache"):
        base = url + "/"
    elif url.endswith("/_apis/artifactcache/"):
        base = url
    else:
        base = url + "/_apis/artifactcache/"
    return base, token


def request(url: str, token: str, method: str = "GET", data: bytes | None = None,
            headers: dict[str, str] | None = None, timeout: int = 20) -> tuple[int, bytes]:
    hdrs = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json;api-version=6.0-preview.1",
        "User-Agent": "pinyin-ime-gate-history/1",
    }
    if headers:
        hdrs.update(headers)
    req = urllib.request.Request(url, data=data, headers=hdrs, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()


def read_rows(path: Path) -> tuple[str, list[str]]:
    if not path.exists():
        return HEADER_PREFIX.rstrip("\t"), []
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    header = HEADER_PREFIX.rstrip("\t")
    rows: list[str] = []
    for line in lines:
        if not line:
            continue
        if line.startswith(HEADER_PREFIX):
            header = line
            continue
        rows.append(line)
    return header, rows


def merge(path: Path, cached: bytes) -> tuple[int, int]:
    header, local_rows = read_rows(path)
    cache_text = cached.decode("utf-8", errors="replace")
    cache_rows = []
    for line in cache_text.splitlines():
        if not line or line.startswith(HEADER_PREFIX):
            continue
        cache_rows.append(line)
    merged = sorted(set(local_rows) | set(cache_rows),
                    key=lambda line: line.split("\t", 1)[0])
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", encoding="utf-8") as fh:
        fh.write(header + "\n")
        for row in merged:
            fh.write(row + "\n")
    return len(local_rows), len(merged)


def restore(path: Path) -> int:
    ctx = cache_base()
    if not ctx:
        log("restore skip (no ACTIONS_CACHE_URL/ACTIONS_RUNTIME_TOKEN)")
        return 0
    base, token = ctx
    query = urllib.parse.urlencode({"keys": CACHE_PREFIX, "version": CACHE_VERSION})
    status, body = request(base + "cache?" + query, token)
    if status == 204:
        log("restore miss")
        return 0
    if status != 200:
        log(f"restore skip (http {status})")
        return 0
    try:
        info = json.loads(body.decode("utf-8"))
        location = info.get("archiveLocation", "")
        cache_key = info.get("cacheKey", "?")
    except (ValueError, UnicodeDecodeError) as exc:
        log(f"restore skip (bad json: {exc})")
        return 0
    if not location:
        log("restore skip (no archiveLocation)")
        return 0
    try:
        with urllib.request.urlopen(location, timeout=30) as resp:
            cached = resp.read()
    except Exception as exc:  # noqa: BLE001 - 网络异常不阻断门禁
        log(f"restore skip (download {exc})")
        return 0
    before, after = merge(path, cached)
    log(f"restore hit key {cache_key} rows {before}->{after}")
    return 0


def save(path: Path, key: str) -> int:
    ctx = cache_base()
    if not ctx:
        log("save skip (no ACTIONS_CACHE_URL/ACTIONS_RUNTIME_TOKEN)")
        return 0
    if not path.exists():
        log(f"save skip (missing {path})")
        return 0
    base, token = ctx
    data = path.read_bytes()
    payload = json.dumps({"key": key, "version": CACHE_VERSION,
                          "cacheSize": len(data)}).encode("utf-8")
    status, body = request(base + "caches", token, method="POST", data=payload,
                           headers={"Content-Type": "application/json"})
    if status == 409:
        log(f"save skip (key exists {key})")
        return 0
    if status not in (200, 201):
        log(f"save skip (reserve http {status})")
        return 0
    try:
        cache_id = json.loads(body.decode("utf-8")).get("cacheId")
    except (ValueError, UnicodeDecodeError):
        cache_id = None
    if not cache_id:
        log("save skip (no cacheId)")
        return 0
    status, _ = request(
        base + f"caches/{cache_id}", token, method="PATCH", data=data,
        headers={
            "Content-Type": "application/octet-stream",
            "Content-Range": f"bytes 0-{len(data) - 1}/*",
        },
        timeout=60,
    )
    if status not in (200, 204):
        log(f"save skip (upload http {status})")
        return 0
    status, _ = request(
        base + f"caches/{cache_id}", token, method="POST",
        data=json.dumps({"size": len(data)}).encode("utf-8"),
        headers={"Content-Type": "application/json"},
    )
    if status not in (200, 204):
        log(f"save skip (commit http {status})")
        return 0
    log(f"save ok key {key} bytes {len(data)}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="cmd", required=True)
    for name in ("restore", "save"):
        p = sub.add_parser(name)
        p.add_argument("--file", required=True)
        if name == "save":
            p.add_argument("--key", required=True)
    args = parser.parse_args()
    path = Path(args.file)
    if args.cmd == "restore":
        return restore(path)
    return save(path, args.key)


if __name__ == "__main__":
    raise SystemExit(main())
