#!/bin/bash
# publish_release.sh — 把 release/<ver>/ 的产物发到 GitHub Release（vX.Y.Z）（v0.9.620）
#
# 为什么要有这一步：0.9.619 之前「发版」只做到「装配 release/<ver>/ + sha256 自检」，
# 到此为止谁都拿不到——分发渠道一直是悬着的（Instabox 要 ALLOW_INSTABOX_DEPLOY=1、
# 对象存储没配、GitHub Release 从来没发过，最后一个 tag 停在 v0.9.252）。
# 这里把「仓库里装配好的目录 → 用户能下载的链接」这条最短路径自动化。
#
# 做什么：
#   1) 校验 release/<ver>/：4 个产物 + SHA256SUMS，且 sha256sum -c 全过（不过就不发）；
#   2) 给当前提交打 annotated tag v<ver> 并推到 origin（已存在且指向 HEAD 就复用）；
#   3) gh release create（已存在则 --clobber 覆盖上传，幂等）；
#   4) 上传 4 个产物 + SHA256SUMS + INSTALL.md + KNOWN-LIMITS.md。
#
# 用法：
#   bash scripts/publish_release.sh --dry-run     # 只校验 + 打印将执行的命令
#   bash scripts/publish_release.sh               # 真发
#   bash scripts/publish_release.sh --force       # 重发（覆盖已有 release 的资源）
#   VERSION_OVERRIDE=0.9.620 bash scripts/publish_release.sh   # 直接发已装配好的某个版本目录
#
# 退出码：0 成功/演练成功；2 环境不全（没 gh、没登录）；3 产物校验不过；4 gh 失败。
set -uo pipefail
_TMPD="$(mktemp -d "${TMPDIR:-/tmp}/publish-release.XXXXXX")"
trap 'rm -rf "$_TMPD"' EXIT

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

DRY=0
FORCE=0
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --force) FORCE=1 ;;
        -h|--help) sed -n '2,26p' "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "未知参数 $a" >&2; exit 2 ;;
    esac
done

# 允许发「已装配好的旧版本目录」（VERSION_OVERRIDE=0.9.620），不必为了重发去改 VERSION。
VERSION="${VERSION_OVERRIDE:-$(tr -d '[:space:]' < VERSION)}"
OUT="release/$VERSION"
TAG="v$VERSION"
REPO_SLUG="${GITHUB_REPO_SLUG:-pixian5/pinyin-ime}"

[ -d "$OUT" ] || { echo "PUBLISH | 缺 $OUT，先跑 bash scripts/make_release_dir.sh" >&2; exit 3; }
ASSETS=(
    "pinyin-ime_${VERSION}-1_amd64.deb"
    "pinyin-ime-cli_${VERSION}-1_amd64.deb"
    "pinyin-ime-${VERSION}-1.x86_64.rpm"
    "pinyin-ime-runtime-${VERSION}-x86_64.tar.gz"
)
for f in "${ASSETS[@]}" SHA256SUMS INSTALL.md KNOWN-LIMITS.md RELEASE-NOTES.md; do
    [ -s "$OUT/$f" ] || { echo "PUBLISH | 缺 $OUT/$f" >&2; exit 3; }
done
if ! ( cd "$OUT" && sha256sum -c SHA256SUMS >/dev/null 2>&1 ); then
    echo "PUBLISH | SHA256SUMS 校验不通过（$OUT），拒绝发布" >&2
    exit 3
fi
echo "PUBLISH | 产物校验 OK：4 产物 + SHA256SUMS 全过（$OUT）"

if ! command -v gh >/dev/null 2>&1; then
    echo "PUBLISH | 没装 gh，装：sudo apt-get install -y gh" >&2
    exit 2
fi
if [ "$DRY" -eq 0 ] && ! gh auth status >/dev/null 2>&1; then
    echo "PUBLISH | gh 未登录：gh auth login" >&2
    exit 2
fi

HEAD_SHA="$(git rev-parse HEAD)"
EXIST_TAG_SHA="$(git rev-parse -q --verify "refs/tags/$TAG^{commit}" 2>/dev/null || true)"

run() {
    if [ "$DRY" -eq 1 ]; then
        printf 'PUBLISH(dry) | %s\n' "$*"
    else
        "$@"
    fi
}

# 1) tag
if [ -n "$EXIST_TAG_SHA" ]; then
    if [ "$EXIST_TAG_SHA" = "$HEAD_SHA" ]; then
        echo "PUBLISH | tag $TAG 已存在于 HEAD，复用"
    elif [ -n "${VERSION_OVERRIDE:-}" ]; then
        # 显式指名某个已装配版本（重发/补正文）：tag 本来就不指向 HEAD，照用即可。
        echo "PUBLISH | tag $TAG 指向 ${EXIST_TAG_SHA:0:8}（VERSION_OVERRIDE 模式，照用）"
    elif [ "$FORCE" -eq 0 ]; then
        echo "PUBLISH | tag $TAG 已存在但指向 ${EXIST_TAG_SHA:0:8}（HEAD ${HEAD_SHA:0:8}），换版本号或加 --force" >&2
        exit 4
    else
        echo "PUBLISH | --force：把 tag $TAG 移到 HEAD"
        run git tag -f -a "$TAG" -m "pinyin-ime $VERSION" >/dev/null
        run git push -f origin "refs/tags/$TAG" >/dev/null 2>&1 || true
    fi
else
    run git tag -a "$TAG" -m "pinyin-ime $VERSION" >/dev/null
    run git push origin "refs/tags/$TAG" >/dev/null 2>&1 || true
fi

# 2) release（存在则上传覆盖）
UPLOAD=()
for f in "${ASSETS[@]}" SHA256SUMS INSTALL.md KNOWN-LIMITS.md; do
    UPLOAD+=("$OUT/$f")
done

if gh release view "$TAG" --repo "$REPO_SLUG" >/dev/null 2>&1; then
    echo "PUBLISH | release $TAG 已存在，覆盖资源（--clobber）"
    run gh release upload "$TAG" --repo "$REPO_SLUG" --clobber "${UPLOAD[@]}" || { echo "PUBLISH | 上传失败" >&2; exit 4; }
    # 正文更新：本机 gh 是 2.4.0（2022），**没有** `gh release edit` 子命令（连 --notes-file/--notes
    # 都按未知参数报错），只能用 REST API PATCH。按 tag 找 id → PATCH body（--input 走 JSON，
    # `-F body=@文件` 在 2.4 里不生效，实测 PATCH 返回 200 但正文没变）。
    if [ "$DRY" -eq 1 ]; then
        printf 'PUBLISH(dry) | gh api -X PATCH repos/%s/releases/<id> --input <json body>\n' "$REPO_SLUG"
    else
        _rid="$(gh api "repos/$REPO_SLUG/releases/tags/$TAG" --jq .id 2>/dev/null || true)"
        if [ -n "$_rid" ]; then
            python3 -c 'import json,sys;print(json.dumps({"body":open(sys.argv[1]).read()}))' \
                "$OUT/RELEASE-NOTES.md" > "$_TMPD/publish_body.json"
            gh api -X PATCH "repos/$REPO_SLUG/releases/$_rid" --input /tmp/publish_body.json >/dev/null \
                || echo "PUBLISH | 提示：release 正文更新失败（资源已传，正文仍是旧版）" >&2
        fi
    fi
else
    run gh release create "$TAG" --repo "$REPO_SLUG" \
        --title "pinyin-ime $VERSION" \
        --notes-file "$OUT/RELEASE-NOTES.md" \
        "${UPLOAD[@]}" || { echo "PUBLISH | 创建 release 失败" >&2; exit 4; }
fi

if [ "$DRY" -eq 1 ]; then
    echo "PUBLISH(dry) | 将发布 ${#UPLOAD[@]} 个附件到 $REPO_SLUG/releases/tag/$TAG"
    exit 0
fi

echo "PUBLISH | 完成：https://github.com/$REPO_SLUG/releases/tag/$TAG"
gh release view "$TAG" --repo "$REPO_SLUG" --json assets --jq '.assets[] | "  \(.name)  \(.size)B"' 2>/dev/null || true
