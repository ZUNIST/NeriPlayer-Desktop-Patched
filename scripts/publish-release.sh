#!/usr/bin/env bash
# 本库专属发版脚本（ZUNIST/NeriPlayer-Desktop-Patched）
# 流程：预检本库更新源 → 构建（带 BUILD_EPOCH）→ 部署到本机 → 打包 zip
#       → neri-update-tool pack/finalize（本库私钥签名）→ verify → 发布 Release
# 用法：bash scripts/publish-release.sh 2.0.3 [--notes path/to/notes.md] [--skip-build]
# 约定：所有 Release 必须同时上传 zip、*.update、neri-update.json、neri-update.json.sig，
#       清单只用本库私钥签名，公钥固定为 EXPECTED_PUBKEY，绝不换回官方密钥/官方清单。
set -euo pipefail

REPO="ZUNIST/NeriPlayer-Desktop-Patched"
PROJECT="C:/Users/zuni/WorkBuddy/2026-11-09-18-30-32/tools/np-port"
INSTALL="C:/YingYong/NeriPlayer"
RELEASE_DIR="C:/Users/zuni/WorkBuddy/2026-11-14-16-32-38"
KEY_FILE="${NERI_UPDATE_KEY_FILE:-C:/Users/zuni/.neri-update/zunist-neriplayer.key}"
EXPECTED_PUBKEY="RRDEJ92BhVbyovPCMvOx0HqM5whTP5tZM6UXgxPJ3r4="

VERSION=""
NOTES=""
SKIP_BUILD=0
CHECK_ONLY=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --notes) NOTES="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --check-only) CHECK_ONLY=1; shift ;;
    *) VERSION="$1"; shift ;;
  esac
done
[[ -n "$VERSION" ]] || { echo "用法: publish-release.sh <版本号，如 2.0.3> [--notes file] [--skip-build]"; exit 1; }
VERSION="${VERSION#v}"
TAG="v${VERSION}"
ZIP_NAME="NeriPlayer-Desktop-Patched-win64-${TAG}.zip"
ASSET_DIR="${RELEASE_DIR}/update_assets-${TAG}"

echo "== 1/8 预检 =="
cd "$PROJECT"
grep -q "github.com/ZUNIST/NeriPlayer-Desktop-Patched/releases/" src-tauri/src/commands/update_cmd/mod.rs \
  || { echo "ERROR: MANIFEST_URL 未指向本库"; exit 1; }
grep -q "github.com/ZUNIST/NeriPlayer-Desktop-Patched" src/modules/update/updateModel.ts \
  || { echo "ERROR: RELEASES_URL 未指向本库"; exit 1; }
grep -q "github.com/ZUNIST/NeriPlayer-Desktop-Patched" src/components/settings/useAboutSettings.ts \
  || { echo "ERROR: PROJECT_REPOSITORY_URL 未指向本库"; exit 1; }
ACTUAL_PUBKEY="$(grep -v '^[[:space:]]*#' src-tauri/update-public-key.txt | tr -d '[:space:]' | head -1)"
[[ "$ACTUAL_PUBKEY" == "$EXPECTED_PUBKEY" ]] \
  || { echo "ERROR: update-public-key.txt 不是本库公钥（当前: $ACTUAL_PUBKEY）"; exit 1; }
[[ -f "$KEY_FILE" ]] || { echo "ERROR: 找不到本库签名私钥: $KEY_FILE"; exit 1; }
export PATH="$USERPROFILE/.cargo/bin:$PATH"
command -v cargo >/dev/null || { echo "ERROR: 找不到 cargo"; exit 1; }
command -v gh >/dev/null || { echo "ERROR: 找不到 gh"; exit 1; }
gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 && { echo "ERROR: Release $TAG 已存在"; exit 1; }
echo "预检通过：更新源与本库公钥均正确"
if [[ "$CHECK_ONLY" == "1" ]]; then echo "CHECK_ONLY 结束"; exit 0; fi

EPOCH="$(date +%s)"

if [[ "$SKIP_BUILD" != "1" ]]; then
  echo "== 2/8 构建（BUILD_EPOCH=$EPOCH） =="
  if [[ -d dist ]]; then mv dist "dist_prev_$(date +%Y%m%d-%H%M%S)"; fi
  NERI_BUILD_EPOCH="$EPOCH" pnpm build
  NERI_BUILD_EPOCH="$EPOCH" npx tauri build --no-bundle --config tauri.buildonly.json
else
  echo "== 2/8 跳过构建 =="
fi

EXE="$PROJECT/src-tauri/target/release/neri-player-desktop.exe"
[[ -f "$EXE" ]] || { echo "ERROR: 构建产物不存在: $EXE"; exit 1; }
echo "== 3/8 校验产物内嵌更新源 =="
grep -aq "$EXPECTED_PUBKEY" "$EXE" || { echo "ERROR: 产物未内嵌本库公钥"; exit 1; }
grep -aq "ZUNIST/NeriPlayer-Desktop-Patched/releases/latest/download/neri-update.json" "$EXE" \
  || { echo "ERROR: 产物未指向本库更新清单"; exit 1; }
echo "产物 OK: $(stat -c '%s' "$EXE") 字节"

echo "== 4/8 部署到本机 =="
if tasklist //FI "IMAGENAME eq neri-player-desktop.exe" 2>/dev/null | grep -qi "neri-player-desktop.exe"; then
  taskkill //F //IM neri-player-desktop.exe >/dev/null 2>&1 || true
  sleep 1
fi
cp -p "$INSTALL/neri-player-desktop.exe" "$INSTALL/neri-player-desktop.exe.previous-$(date +%Y%m%d-%H%M%S)"
cp "$EXE" "$INSTALL/neri-player-desktop.exe"
echo "已部署: $(sha256sum "$INSTALL/neri-player-desktop.exe" | awk '{print $1}')"

echo "== 5/8 打包 zip =="
rm -f "${RELEASE_DIR}/${ZIP_NAME}"
python - "$EXE" "$INSTALL" "${RELEASE_DIR}/${ZIP_NAME}" <<'PY'
import sys, zipfile
from pathlib import Path
exe, install, out = Path(sys.argv[1]), Path(sys.argv[2]), Path(sys.argv[3])
with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=6) as zf:
    zf.write(exe, "neri-player-desktop.exe")
    zf.write(install / "uninstall.exe", "uninstall.exe")
    for folder in ("ffmpeg", "neural"):
        for p in sorted((install / folder).rglob("*")):
            if p.is_file():
                zf.write(p, f"{folder}/{p.relative_to(install / folder).as_posix()}")
print("ZIP_SIZE", out.stat().st_size)
PY

echo "== 6/8 生成本库签名更新资产 =="
rm -rf "$ASSET_DIR"; mkdir -p "$ASSET_DIR"
EXCLUDES=(--exclude uninstall.exe)
while IFS= read -r f; do
  EXCLUDES+=(--exclude "$f")
done < <(cd "$INSTALL" && find . -maxdepth 1 -type f \( -name 'neri-player-desktop.exe.previous-*' -o -name 'neri-player-desktop.exe.original-*' \) -printf '%f\n')
BASE_URL="https://github.com/${REPO}/releases/download/${TAG}"
cargo run -q --manifest-path "$PROJECT/src-tauri/Cargo.toml" -p neri-update --no-default-features --bin neri-update-tool -- \
  pack --platform windows-x86_64 --tree "$INSTALL" \
  --stem "NeriPlayer-Desktop-Patched-win64-${TAG}" --base-url "$BASE_URL" \
  --out "$ASSET_DIR" "${EXCLUDES[@]}"
export NERI_UPDATE_SIGNING_KEY="$(cat "$KEY_FILE")"
cargo run -q --manifest-path "$PROJECT/src-tauri/Cargo.toml" -p neri-update --no-default-features --bin neri-update-tool -- \
  finalize --version "$VERSION" --build-epoch "$EPOCH" --release-tag "$TAG" \
  --release-url "https://github.com/${REPO}/releases/tag/${TAG}" \
  --fragments "$ASSET_DIR" --out "$ASSET_DIR" --public-key "$EXPECTED_PUBKEY"
cargo run -q --manifest-path "$PROJECT/src-tauri/Cargo.toml" -p neri-update --no-default-features --bin neri-update-tool -- \
  verify --manifest "$ASSET_DIR/neri-update.json" --public-key "$EXPECTED_PUBKEY"
ls -lh "$ASSET_DIR"

echo "== 7/8 发布 Release =="
NOTES_ARGS=()
if [[ -n "$NOTES" ]]; then NOTES_ARGS=(--notes-file "$NOTES"); else NOTES_ARGS=(--notes "本库签名发布 ${TAG}"); fi
TARGET="$(gh api "repos/${REPO}/git/ref/heads/main" --jq .object.sha)"
gh release create "$TAG" --repo "$REPO" --target "$TARGET" --title "${TAG} · 本库签名发布" \
  "${NOTES_ARGS[@]}" "${RELEASE_DIR}/${ZIP_NAME}" \
  "$ASSET_DIR"/*.update "$ASSET_DIR/neri-update.json" "$ASSET_DIR/neri-update.json.sig"

echo "== 8/8 线上验签 =="
curl -sL -o "${ASSET_DIR}/online.json" "https://github.com/${REPO}/releases/latest/download/neri-update.json"
curl -sL -o "${ASSET_DIR}/online.json.sig" "https://github.com/${REPO}/releases/latest/download/neri-update.json.sig"
cargo run -q --manifest-path "$PROJECT/src-tauri/Cargo.toml" -p neri-update --no-default-features --bin neri-update-tool -- \
  verify --manifest "$ASSET_DIR/online.json" --public-key "$EXPECTED_PUBKEY"
echo "DONE: ${TAG} 已发布并用本库公钥验签通过"
