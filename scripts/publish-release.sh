#!/usr/bin/env bash
# 本库专属发版脚本（ZUNIST/NeriPlayer-Desktop-Patched）
# 流程：预检本库更新源 → 构建（带 BUILD_EPOCH）→ 校验 exe 内嵌 → 部署到本机 → 打包 zip
#       → neri-update-tool pack（生成 fragment + .update）→ 创建 draft Release 上传未签名资产
#       → 触发 GitHub Actions「Release (fork signing key)」用仓库 Secret 完成 finalize 签名、验签并发布
#       → 本地拉取线上清单再用本库公钥验签
# 说明：签名私钥只存在 GitHub 仓库 Secret NERI_UPDATE_SIGNING_KEY，本机不保存，发布产物也不包含。
# 用法：bash scripts/publish-release.sh 2.0.3 [--notes path/to/notes.md] [--skip-build] [--check-only]
set -euo pipefail

REPO="ZUNIST/NeriPlayer-Desktop-Patched"
PROJECT="C:/Users/zuni/WorkBuddy/2026-11-09-18-30-32/tools/np-port"
INSTALL="C:/YingYong/NeriPlayer"
RELEASE_DIR="C:/Users/zuni/WorkBuddy/2026-11-14-16-32-38"
EXPECTED_PUBKEY="RRDEJ92BhVbyovPCMvOx0HqM5whTP5tZM6UXgxPJ3r4="
SIGN_WORKFLOW="release-signed.yml"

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
[[ -n "$VERSION" ]] || { echo "用法: publish-release.sh <版本号，如 2.0.3> [--notes file] [--skip-build] [--check-only]"; exit 1; }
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
[[ -f ".github/workflows/${SIGN_WORKFLOW}" ]] || { echo "ERROR: 缺少签名工作流 ${SIGN_WORKFLOW}"; exit 1; }
export PATH="$USERPROFILE/.cargo/bin:$PATH"
command -v cargo >/dev/null || { echo "ERROR: 找不到 cargo"; exit 1; }
command -v gh >/dev/null || { echo "ERROR: 找不到 gh"; exit 1; }
gh workflow view "$SIGN_WORKFLOW" --repo "$REPO" >/dev/null 2>&1 \
  || { echo "ERROR: 远端仓库缺少工作流 ${SIGN_WORKFLOW}，请先推送 .github/workflows/${SIGN_WORKFLOW}"; exit 1; }
gh secret list --repo "$REPO" 2>/dev/null | grep -q '^NERI_UPDATE_SIGNING_KEY' \
  || { echo "ERROR: 仓库 Secret NERI_UPDATE_SIGNING_KEY 未配置"; exit 1; }
gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 && { echo "ERROR: Release $TAG 已存在"; exit 1; }
echo "预检通过：更新源、本库公钥、签名工作流与 Secret 均就绪"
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

echo "== 6/8 生成未签名 fragment 与 .update blob =="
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
ls -lh "$ASSET_DIR"

echo "== 7/8 创建 draft Release 并触发 CI 签名 =="
NOTES_ARGS=()
if [[ -n "$NOTES" ]]; then NOTES_ARGS=(--notes-file "$NOTES"); else NOTES_ARGS=(--notes "本库签名发布 ${TAG}"); fi
TARGET="$(gh api "repos/${REPO}/git/ref/heads/main" --jq .object.sha)"
gh release create "$TAG" --repo "$REPO" --draft --target "$TARGET" --title "${TAG} · 本库签名发布" \
  "${NOTES_ARGS[@]}" "${RELEASE_DIR}/${ZIP_NAME}" \
  "$ASSET_DIR"/*.update "$ASSET_DIR"/*.fragment.json
gh workflow run "$SIGN_WORKFLOW" --repo "$REPO" --ref main \
  -f "tag=$TAG" -f "version=$VERSION" -f "build_epoch=$EPOCH" -f "publish=true"
RUN_ID=""
for _ in 1 2 3 4 5 6; do
  RUN_ID="$(gh run list --repo "$REPO" --workflow "$SIGN_WORKFLOW" --event workflow_dispatch --limit 5 \
    --json databaseId,displayTitle,createdAt --jq '[.[] | select(.displayTitle | contains("'"$TAG"'"))][0].databaseId // empty' 2>/dev/null || true)"
  if [[ -z "$RUN_ID" ]]; then
    RUN_ID="$(gh run list --repo "$REPO" --workflow "$SIGN_WORKFLOW" --event workflow_dispatch --limit 1 --json databaseId --jq '.[0].databaseId // empty')"
  fi
  [[ -n "$RUN_ID" ]] && break
  sleep 3
done
[[ -n "$RUN_ID" ]] || { echo "ERROR: 未找到刚触发的签名工作流运行，请到 Actions 页面查看"; exit 1; }
echo "等待 workflow run $RUN_ID ..."
gh run watch "$RUN_ID" --repo "$REPO" --exit-status

echo "== 8/8 线上验签 =="
gh release view "$TAG" --repo "$REPO" --json isDraft,assets --jq '{isDraft, assets: [.assets[].name]}'
curl -sL -o "${ASSET_DIR}/online.json" "https://github.com/${REPO}/releases/latest/download/neri-update.json"
curl -sL -o "${ASSET_DIR}/online.json.sig" "https://github.com/${REPO}/releases/latest/download/neri-update.json.sig"
cargo run -q --manifest-path "$PROJECT/src-tauri/Cargo.toml" -p neri-update --no-default-features --bin neri-update-tool -- \
  verify --manifest "${ASSET_DIR}/online.json" --public-key "$EXPECTED_PUBKEY"
echo "DONE: ${TAG} 已由 CI Secret 签名并发布，线上清单本库公钥验签通过"
