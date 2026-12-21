#!/bin/bash
set -euo pipefail

# Build and embed the pure-Go morphcode daemon inside Morph Code.app/Contents/Helpers/morphcode
# so a brand-new Mac runs Morph Code immediately with zero prerequisites.

if [[ "${SKIP_BUNDLE_MORPHCODE:-0}" == "1" || "${SKIP_MORPHCODE_BUNDLE:-0}" == "1" ]]; then
  echo "note: skipping bundled morphcode build"
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MORPHCODE_DIR="$REPO_ROOT/morphcode"
DEST_DIR="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers"
DEST_BIN="${DEST_DIR}/morphcode"

mkdir -p "$DEST_DIR"

GO_BIN=""
for cand in "${GO_BIN:-}" "$(command -v go 2>/dev/null || true)" "${GOROOT:-}/bin/go" /opt/homebrew/bin/go /usr/local/go/bin/go /usr/local/bin/go "${HOME}/.local/share/mise/shims/go"; do
  if [[ -n "$cand" && -x "$cand" ]]; then
    GO_BIN="$cand"
    break
  fi
done

if [[ -z "$GO_BIN" ]]; then
  if [[ -x "$DEST_BIN" ]]; then
    echo "note: go not found in PATH; keeping existing bundled morphcode at $DEST_BIN"
    exit 0
  fi
  echo "warning: go toolchain not found; Morph Code.app built without bundled morphcode"
  exit 0
fi

GOARCH_TARGET="arm64"
if [[ "${ARCHS:-}" == *"x86_64"* && "${ARCHS:-}" != *"arm64"* ]]; then
  GOARCH_TARGET="amd64"
elif [[ "$(uname -m)" == "x86_64" && "${ARCHS:-}" != *"arm64"* ]]; then
  GOARCH_TARGET="amd64"
fi

echo "Bundling morphcode (darwin/${GOARCH_TARGET}) -> ${DEST_BIN}"
(
  cd "$MORPHCODE_DIR"
  CGO_ENABLED=0 GOOS=darwin GOARCH="$GOARCH_TARGET" "$GO_BIN" build -trimpath -ldflags="-s -w" -o "$DEST_BIN" ./cmd/morphcode
)
chmod +x "$DEST_BIN"

INFO_PLIST_DEST="${TARGET_BUILD_DIR}/${INFOPLIST_PATH:-${CONTENTS_FOLDER_PATH}/Info.plist}"
if [[ -f "$INFO_PLIST_DEST" ]]; then
  BIN_SHA256="$(shasum -a 256 "$DEST_BIN" | awk '{print $1}')"
  /usr/libexec/PlistBuddy -c "Set :MorphCodeBinarySHA256 $BIN_SHA256" "$INFO_PLIST_DEST" 2>/dev/null \
    || /usr/libexec/PlistBuddy -c "Add :MorphCodeBinarySHA256 string $BIN_SHA256" "$INFO_PLIST_DEST" 2>/dev/null || true
fi
