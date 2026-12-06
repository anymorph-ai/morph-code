#!/bin/bash
set -euo pipefail

# Build and embed the pure-Go morphcode daemon inside Morph Code.app/Contents/Helpers/morphcode
# so a brand-new Mac runs Morph Code immediately with zero prerequisites.

if [[ "${SKIP_BUNDLE_MORPHCODE:-0}" == "1" ]]; then
  echo "note: SKIP_BUNDLE_MORPHCODE=1 set; skipping bundled morphcode build"
  exit 0
fi

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MORPHCODE_DIR="$REPO_ROOT/morphcode"
DEST_DIR="${TARGET_BUILD_DIR}/${CONTENTS_FOLDER_PATH}/Helpers"
DEST_BIN="${DEST_DIR}/morphcode"

mkdir -p "$DEST_DIR"

GO_BIN=""
for cand in "$(command -v go 2>/dev/null || true)" /opt/homebrew/bin/go /usr/local/go/bin/go /usr/local/bin/go; do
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
