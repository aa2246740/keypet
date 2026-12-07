#!/usr/bin/env bash
# 本地真机全量裁判 + 打包 DMG / ZIP / SHA256SUMS，以及可选打标发版脚本。
# 默认仅在 dist/ 生成本地安装包，不修改 git 标签也不推送远端。
#
# 用法：
#   bash scripts/package-release.sh 1.0.0                  # 跑全量 15 项裁判并输出 dist/
#   bash scripts/package-release.sh 1.0.0 --skip-tests     # 仅用于 CI 无 Metal GPU 环境（仍校验包卫生）
#   KEYPET_CONFIRM_PUBLISH=1 bash scripts/package-release.sh 1.0.0 --publish
#                                                          # 裁判通过后打 v1.0.0 标签并推送触发 GitHub Release
#   KEYPET_CONFIRM_PUBLISH=1 bash scripts/package-release.sh 1.0.0 --gh-release [--draft]
#                                                          # 裁判通过后推送标签并直接上传本机构建产物到 GitHub Release

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
  echo "Usage: bash scripts/package-release.sh <version> [--skip-tests] [--publish | --gh-release] [--draft] [--prerelease]" >&2
  exit 2
}

[ $# -ge 1 ] || usage
RAW_VER="$1"
shift
VERSION="${RAW_VER#v}"
TAG="v${VERSION}"

if ! [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?$ ]]; then
  echo "ERROR: Invalid semantic version '${RAW_VER}' (expected e.g. 1.0.0 or 1.0.1-beta.1)" >&2
  exit 2
fi

SKIP_TESTS=0
MODE="local"
IS_DRAFT=0
IS_PRERELEASE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --skip-tests)    SKIP_TESTS=1 ;;
    --publish)       MODE="publish" ;;
    --gh-release)    MODE="gh-release" ;;
    --draft)         IS_DRAFT=1 ;;
    --prerelease)    IS_PRERELEASE=1 ;;
    -h|--help)       usage ;;
    *)               echo "ERROR: Unknown option '$1'" >&2; usage ;;
  esac
  shift
done

if [ "$MODE" != "local" ]; then
  if [ "$SKIP_TESTS" -eq 1 ]; then
    echo "ERROR: Refusing to publish with --skip-tests enabled." >&2
    exit 2
  fi
  if [ "${KEYPET_CONFIRM_PUBLISH:-0}" != "1" ]; then
    echo "ERROR: Set KEYPET_CONFIRM_PUBLISH=1 to confirm pushing tag ${TAG} / publishing release." >&2
    exit 2
  fi
  BRANCH="$(git rev-parse --abbrev-ref HEAD)"
  if [ "$BRANCH" != "main" ]; then
    echo "ERROR: Releases must be cut from 'main' (current branch: ${BRANCH})." >&2
    exit 2
  fi
  if [ -n "$(git status --porcelain)" ]; then
    echo "ERROR: Working tree is dirty. Commit or stash changes before publishing." >&2
    exit 2
  fi
  if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null; then
    echo "ERROR: Tag ${TAG} already exists locally." >&2
    exit 2
  fi
fi

ARCH="${KEYPET_ARCH:-$(uname -m)}"
BUILD_NUM="${KEYPET_BUILD_NUMBER:-$(git rev-list --count HEAD 2>/dev/null || echo 1)}"
DIST_DIR="$ROOT_DIR/dist"
APP_DIR="$ROOT_DIR/build/KeyPet.app"
SIGN_ID="${KEYPET_SIGN_IDENTITY:--}"
NOTARIZED=0
[ -n "${KEYPET_NOTARY_PROFILE:-}" ] && NOTARIZED=1

echo "==> [1/4] Verify (version=${VERSION}, build=${BUILD_NUM}, arch=${ARCH})"
if [ "$SKIP_TESTS" -eq 0 ]; then
  python3 "$ROOT_DIR/tests/run_judge.py"
else
  echo "WARNING: --skip-tests requested; running build + static bundle hygiene check only."
fi

echo "==> [2/4] Build release bundle (${TAG})"
KEYPET_VERSION="$VERSION" \
KEYPET_BUILD_NUMBER="$BUILD_NUM" \
KEYPET_ARCH="$ARCH" \
KEYPET_SIGN_IDENTITY="$SIGN_ID" \
  bash "$ROOT_DIR/build.sh"

# 始终复核包内许可、角色包、白名单与 audit.json
python3 - <<'PY'
import importlib.util, pathlib, sys
p = pathlib.Path("tests/run_judge.py").resolve()
spec = importlib.util.spec_from_file_location("kp_judge", p)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.check_hygiene()
print("HYGIENE_OK")
PY

echo "==> [3/4] Package DMG, ZIP, and SHA256SUMS into dist/"
rm -rf "$DIST_DIR"
mkdir -p "$DIST_DIR"

ZIP_NAME="KeyPet-${TAG}-macos-${ARCH}.zip"
DMG_NAME="KeyPet-${TAG}-macos-${ARCH}.dmg"
NOTES_FILE="$DIST_DIR/RELEASE_NOTES-${TAG}.md"

ditto -c -k --keepParent "$APP_DIR" "$DIST_DIR/$ZIP_NAME"

STAGING="$(mktemp -d "${TMPDIR:-/tmp}/keypet-dmg.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT
cp -R "$APP_DIR" "$STAGING/KeyPet.app"
ln -s /Applications "$STAGING/Applications"
hdiutil create \
  -volname "KeyPet ${TAG}" \
  -srcfolder "$STAGING" \
  -ov \
  -format UDZO \
  -imagekey zlib-level=9 \
  "$DIST_DIR/$DMG_NAME" >/dev/null

# 若已签名且配置了公证 profile，顺带对 DMG 做公证与装订
if [ "$NOTARIZED" -eq 1 ] && [ "$SIGN_ID" != "-" ]; then
  codesign --force --timestamp --sign "$SIGN_ID" "$DIST_DIR/$DMG_NAME"
  xcrun notarytool submit "$DIST_DIR/$DMG_NAME" --keychain-profile "$KEYPET_NOTARY_PROFILE" --wait
  xcrun stapler staple "$DIST_DIR/$DMG_NAME"
fi

(
  cd "$DIST_DIR"
  shasum -a 256 "$DMG_NAME" "$ZIP_NAME" > SHA256SUMS.txt
)

SIGN_MODE="ad-hoc (未公证 / unnotarized)"
if [ "$NOTARIZED" -eq 1 ] && [ "$SIGN_ID" != "-" ]; then
  SIGN_MODE="Developer ID signed & Apple notarized"
elif [ "$SIGN_ID" != "-" ]; then
  SIGN_MODE="Signed (unnotarized)"
fi

GATEKEEPER_NOTE=""
if [ "$NOTARIZED" -eq 0 ]; then
  GATEKEEPER_NOTE=$'\n### 首次打开提示（未公证版本）\n\n若 macOS 提示“已损坏”或“无法验证开发者”，拖入 `/Applications` 后在终端执行一次：\n\n```bash\nxattr -cr /Applications/KeyPet.app\nopen /Applications/KeyPet.app\n```\n'
fi

TEST_NOTE="全部 15 项离线裁判（含 510 姿态碰撞扫描与 Metal 渲染校验）已通过。"
if [ "$SKIP_TESTS" -eq 1 ]; then
  TEST_NOTE="本次构建在无 Metal GPU 环境中仅执行了编译与包卫生校验（建议在 Apple Silicon 本机运行 \`python3 tests/run_judge.py\`）。"
fi

cat > "$NOTES_FILE" <<EOF
## KeyPet ${TAG} (macOS ${ARCH})

纯原生 macOS 键鼠同步桌宠（Swift + Metal + SwiftUI，零 Electron / 零 WebView）。内置 4 款角色：\`glm-fennec\`、\`claude-chibi\`、\`deepseek-whalechan\`、\`naiwa-v7-classic\`。

- 系统要求：macOS 14.0+（Apple Silicon）
- 签名状态：${SIGN_MODE}
- 测试状态：${TEST_NOTE}
- 许可协议：源码采用 \`PolyForm Noncommercial 1.0.0\`，内置角色资源采用 \`CC BY-NC-SA 4.0\`（源码公开，仅限个人及非商用免费）。

### 安装与权限

1. 下载 \`${DMG_NAME}\`，双击打开并将 \`KeyPet.app\` 拖入 \`Applications\`（或解压 \`${ZIP_NAME}\`）。
2. 首次启动请在系统设置中授予 **输入监控（Input Monitoring）**（全局键鼠同步）与 **辅助功能（Accessibility）**（密码框自动 180° 转身闭眼）。
${GATEKEEPER_NOTE}
### SHA-256

\`\`\`
$(cat "$DIST_DIR/SHA256SUMS.txt")
\`\`\`
EOF

echo "==> [4/4] Done"
ls -lh "$DIST_DIR/$DMG_NAME" "$DIST_DIR/$ZIP_NAME" "$DIST_DIR/SHA256SUMS.txt"
cat "$DIST_DIR/SHA256SUMS.txt"

if [ "$MODE" = "publish" ]; then
  echo "==> Pushing main and tag ${TAG} to trigger GitHub Actions release..."
  git tag -a "$TAG" -m "Release ${TAG}"
  git push origin main "$TAG"
  echo "PUBLISHED tag=${TAG} (check GitHub Actions for release assets)"
elif [ "$MODE" = "gh-release" ]; then
  command -v gh >/dev/null 2>&1 || { echo "ERROR: gh CLI not installed." >&2; exit 1; }
  echo "==> Creating GitHub Release ${TAG} from verified local build..."
  git tag -a "$TAG" -m "Release ${TAG}"
  git push origin main "$TAG"
  GH_FLAGS=(--title "KeyPet ${TAG}" --notes-file "$NOTES_FILE")
  [ "$IS_DRAFT" -eq 1 ] && GH_FLAGS+=(--draft)
  [ "$IS_PRERELEASE" -eq 1 ] && GH_FLAGS+=(--prerelease)
  gh release create "$TAG" \
    "$DIST_DIR/$DMG_NAME" \
    "$DIST_DIR/$ZIP_NAME" \
    "$DIST_DIR/SHA256SUMS.txt" \
    "${GH_FLAGS[@]}"
fi
