#!/bin/bash
# build-wheels-delta.sh — 构建差分 wheel 包（CI 用，dispatch 时随 Release 上传）
#
# 产物: wheels-delta-v${HERMES_VERSION}.tar.gz
#   = deps(目标核心版本) - deps(上一核心版本) 的 wheel 集合（x86_64 + aarch64, cp314）
#   设备端 hermes-runtime.sh 在 offline 缓存未命中时优先用它做本地 --find-links 安装，
#   单文件走 GitHub CDN 通道，远快于逐包访问 PyPI 镜像；基准不匹配自动回退镜像（全量仍走镜像）。
#
# 差分原理：上游 pyproject 对依赖全部精确锁版本 → 同一 pin 必为同一 wheel 文件名，
# 按「目标集合 - 基准集合」的文件名差集即为需要新增/变更的 wheel，无需设备上报状态。
# 基准版本 = 已发布 release 中第一个 HERMES_VERSION 与目标不同的核心版本。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
cd "$ROOT"

TARGET_VER="$(grep '^HERMES_VERSION=' config/bootstrap/hermes-version.env | cut -d= -f2)"
TARGET_TAG="$(grep '^HERMES_TAG=' config/bootstrap/hermes-version.env | cut -d= -f2)"
TARGET_TAG="${TARGET_TAG:-v${TARGET_VER}}"
GH_REPO="${GITHUB_REPOSITORY:-HanYunChenLuo/fnos-hermes-agent}"
UPSTREAM="https://github.com/NousResearch/hermes-agent.git"
PYVER="$(grep '^HERMES_PYTHON_VERSION=' config/bootstrap/hermes-version.env | cut -d= -f2)"
PYVER="${PYVER:-3.14}"
ASSET="wheels-delta-v${TARGET_VER}.tar.gz"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "===== wheels delta: target core v${TARGET_VER} (tag ${TARGET_TAG}) ====="

# ── 1. 确定基准核心版本：遍历已发布 release（新→旧），取第一个 HERMES_VERSION 不同的 ──
BASE_VER=""; BASE_TAG=""
for TAG in $(gh release list -R "$GH_REPO" --limit 30 --exclude-drafts --json tagName -q '.[].tagName' 2>/dev/null); do
  ENV_URL="https://raw.githubusercontent.com/${GH_REPO}/${TAG}/config/bootstrap/hermes-version.env"
  V="$(curl -fsSL --max-time 20 "$ENV_URL" 2>/dev/null | grep '^HERMES_VERSION=' | cut -d= -f2 || true)"
  T="$(curl -fsSL --max-time 20 "$ENV_URL" 2>/dev/null | grep '^HERMES_TAG=' | cut -d= -f2 || true)"
  [ -z "$V" ] && continue
  if [ "$V" != "$TARGET_VER" ]; then BASE_VER="$V"; BASE_TAG="${T:-v${V}}"; break; fi
done
if [ -z "$BASE_VER" ]; then
  echo "no differing base core version found among published releases — skip delta asset"
  exit 0
fi
echo "delta base: v${BASE_VER} (tag ${BASE_TAG})"

# ── 2. 源码：目标已在 app/hermes-src（build-fpk.sh 已 clone）；基准浅 clone 上游 ──
if [ ! -f app/hermes-src/pyproject.toml ]; then
  echo "target hermes-src missing (build-fpk.sh not run yet?) — skip delta asset"
  exit 0
fi
git clone -q --depth 1 --branch "$BASE_TAG" "$UPSTREAM" "$WORK/base-src"

# ── 3. 工具就绪 ──
python3 -m pip install -q uv 2>/dev/null || pipx install uv 2>/dev/null || true
command -v uv >/dev/null 2>&1 || export PATH="$HOME/.local/bin:$PATH"
command -v uv >/dev/null 2>&1 || { echo "FATAL: uv unavailable"; exit 1; }
echo "uv: $(uv --version)"

# ── 4. 解析 + 下载某一版本的依赖 wheel（双架构）──
#  $1=源码目录 $2=输出目录；输出目录内为该版本全部依赖 wheel（两架构去重后并集）
resolve_and_download() {
  local src="$1" out="$2" uvplat pipplats ovr req
  mkdir -p "$out"
  # 提取 [tool.uv] override-dependencies（与设备端 install_hermes_runtime 同源逻辑）
  ovr="$(mktemp)"
  python3 - "$src/pyproject.toml" >"$ovr" <<'PY'
import sys, tomllib
with open(sys.argv[1], "rb") as f:
    cfg = tomllib.load(f)
for r in cfg.get("tool", {}).get("uv", {}).get("override-dependencies", []):
    print(r)
PY
  for arch in x86_64 aarch64; do
    case "$arch" in
      x86_64) uvplat="x86_64-unknown-linux-gnu"; pipplats="--platform manylinux2014_x86_64 --platform manylinux_2_28_x86_64" ;;
      aarch64) uvplat="aarch64-unknown-linux-gnu"; pipplats="--platform manylinux2014_aarch64 --platform manylinux_2_28_aarch64" ;;
    esac
    req="$(mktemp)"
    echo "  resolving ${src##*/} [all,voice] for ${arch} py${PYVER} ..."
    uv pip compile "$src/pyproject.toml" --extra all --extra voice --overrides "$ovr" \
      --python-version "$PYVER" --python-platform "$uvplat" \
      --no-header --no-emit-package hermes-agent -o "$req"
    echo "  downloading wheels for ${arch} ..."
    python3 -m pip download -r "$req" --no-deps --only-binary=:all: \
      --python-version "$PYVER" $pipplats -d "$out" -q
    rm -f "$req"
  done
  rm -f "$ovr"
}

echo "===== resolving target v${TARGET_VER} ====="
resolve_and_download "$ROOT/app/hermes-src" "$WORK/target-wheels"
echo "===== resolving base v${BASE_VER} ====="
resolve_and_download "$WORK/base-src" "$WORK/base-wheels"

# ── 5. 文件名差集 → delta ──
mkdir -p "$WORK/delta"
ADDED=0
while IFS= read -r whl; do
  base_name="$(basename "$whl")"
  if [ ! -f "$WORK/base-wheels/$base_name" ] && [ ! -f "$WORK/delta/$base_name" ]; then
    cp "$whl" "$WORK/delta/$base_name"
    ADDED=$((ADDED+1))
  fi
done < <(find "$WORK/target-wheels" -name '*.whl' | sort)
REMOVED=$(( $(find "$WORK/base-wheels" -name '*.whl' | wc -l) ))
TARGET_COUNT=$(( $(find "$WORK/target-wheels" -name '*.whl' | wc -l) ))
echo "target wheels: ${TARGET_COUNT}, base wheels: ${REMOVED}, delta (new/changed): ${ADDED}"

if [ "$ADDED" -eq 0 ]; then
  echo "dependencies unchanged between v${BASE_VER} and v${TARGET_VER} — skip delta asset"
  exit 0
fi

# ── 6. 打包（gzip：设备端 tar 通吃，无需 zstd）──
tar czf "$ROOT/$ASSET" -C "$WORK/delta" .
echo "===== delta asset ready: $ASSET ($(du -h "$ROOT/$ASSET" | cut -f1), ${ADDED} wheels) ====="
