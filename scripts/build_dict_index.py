#!/usr/bin/env python3
"""把 libime 文本词典转成只读 mmap 索引（v0.9.246）。

目的：50 万词二进制词典在启动时解析约 300ms。这里把解析移到离线一次，
运行时只 mmap 索引并按完整拼音哈希查询；不解析二进制、不建 trie。

输入格式（libime 文本）：
    词 拼音'拼音 0.0
输出：
    magic "PYMIDX1\0" + slot_bits + slot_count + pool_offset + pool_size
    slots[slot_count] = uint64 池内绝对偏移（0 为空）
    pool 记录：uint32 next_rel(0xffffffff 结束) + uint16 key_len + uint16 word_len
               + key + word
"""
from __future__ import annotations
import argparse
import struct
import sys
from pathlib import Path

MAGIC = b"PYMIDX1\0"
SENTINEL = 0xFFFFFFFF


def fnv1a(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h ^= b
        h = (h * 0x100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("source", type=Path)
    ap.add_argument("dest", type=Path)
    ap.add_argument("--slot-bits", type=int, default=20)
    args = ap.parse_args()

    entries = []
    with args.source.open(encoding="utf-8", errors="ignore") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) < 2:
                continue
            word, pinyin = parts[0], parts[1]
            key = "".join(ch for ch in pinyin if "a" <= ch <= "z")
            if not key:
                continue
            entries.append((key, word))
    if not entries:
        print("no entries", file=sys.stderr)
        return 1

    slot_bits = args.slot_bits
    slot_count = 1 << slot_bits
    while slot_count < len(entries) * 2:
        slot_bits += 1
        slot_count = 1 << slot_bits

    slots = [0] * slot_count
    used = [False] * slot_count
    pool = bytearray()
    for key, word in entries:
        kb = key.encode("ascii")
        wb = word.encode("utf-8")
        if len(kb) > 0xFFFF or len(wb) > 0xFFFF:
            continue
        idx = fnv1a(kb) & (slot_count - 1)
        old = slots[idx] if used[idx] else None
        rel = len(pool)
        pool += struct.pack("<IHH", SENTINEL if old is None else old,
                            len(kb), len(wb))
        pool += kb + wb
        slots[idx] = rel
        used[idx] = True

    header_size = 40
    pool_offset = header_size + slot_count * 8
    abs_slots = [pool_offset + v if used[i] else 0 for i, v in enumerate(slots)]
    header = MAGIC + struct.pack("<IIQQQ", 1, slot_bits, slot_count,
                                 pool_offset, len(pool))
    assert len(header) == header_size
    with args.dest.open("wb") as f:
        f.write(header)
        f.write(struct.pack("<%dQ" % slot_count, *abs_slots))
        f.write(pool)
    print(f"{args.dest}: entries={len(entries)} slots={slot_count} "
          f"size={args.dest.stat().st_size} bytes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
