#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="$ROOT/.build/tailscale"
GO_VERSION="${GO_VERSION:-1.27.4}"
TAILSCALE_VERSION="${TAILSCALE_VERSION:-v1.106.4}"
PREPROCESS_DIR="${PREPROCESS_DIR:-$ROOT/dist/preprocess}"
host="$(uname -m)"
case "$host" in arm64) ;; x86_64) host=amd64 ;; *) echo "Unsupported Go host: $host" >&2; exit 1 ;; esac
case "${TARGET_ARCH:-$(uname -m)}" in
  arm64|aarch64) export GOARCH=arm64; clang_arch=arm64 ;;
  x86_64|amd64) export GOARCH=amd64; clang_arch=x86_64 ;;
  *) echo "Unsupported TARGET_ARCH: $TARGET_ARCH" >&2; exit 1 ;;
esac
[[ "$GO_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ && "$TAILSCALE_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "Use exact releases, e.g. GO_VERSION=1.27.4 TAILSCALE_VERSION=v1.106.4." >&2; exit 1;
}
toolchain="$CACHE/go$GO_VERSION-darwin-$host"
mkdir -p "$CACHE/tmp" "$PREPROCESS_DIR"
if [ ! -x "$toolchain/bin/go" ]; then
  archive="go$GO_VERSION.darwin-$host.tar.gz"
  work="$(mktemp -d "$CACHE/tmp/download.XXXXXX")"
  trap 'trash "$work"' EXIT
  case "$archive" in
    go1.27.4.darwin-arm64.tar.gz) checksum=91a44a2b8a716600ad94a4f143e156116620db8828086a6e3602291be9bd0bb4 ;;
    go1.27.4.darwin-amd64.tar.gz) checksum=2b799377704ef12db39bd254995d5c348c9cc8d86562ca817724390e56c38f43 ;;
    *) checksum="$(curl -fsSL 'https://go.dev/dl/?mode=json&include=all' | python3 -c 'import json,sys; print(next(f["sha256"] for r in json.load(sys.stdin) for f in r["files"] if f["filename"]==sys.argv[1]))' "$archive")" ;;
  esac
  curl -fLsS --retry 2 "https://go.dev/dl/$archive" -o "$work/$archive" || {
    echo "Missing Go $GO_VERSION. Download $archive into $toolchain or build with WITH_TAILSCALE=0." >&2; exit 1;
  }
  (cd "$work" && printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -)
  tar -xzf "$work/$archive" -C "$work"
  if ! python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$work/go" "$toolchain"; then
    [ -x "$toolchain/bin/go" ] || { echo "Could not install the local toolchain at $toolchain." >&2; exit 1; }
  fi
fi

export GOOS=darwin CGO_ENABLED=1 GOTOOLCHAIN=local GOENV=off GOTELEMETRY=off
export GOBIN="$CACHE/bin/$GOARCH" GOPATH="$CACHE/gopath" GOMODCACHE="$CACHE/mod" GOCACHE="$CACHE/cache" GOTMPDIR="$CACHE/tmp"
go="$toolchain/bin/go"
if [ ! -x "$go" ] || [ "$("$go" env GOVERSION)" != "go$GO_VERSION" ]; then
  echo "Expected Go $GO_VERSION at $toolchain/bin/go." >&2
  exit 1
fi
# 使用与当前 Xcode 配套的 SDK，避免混用 CommandLineTools 的链接库。
unset SDKROOT
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT MACOSX_DEPLOYMENT_TARGET=13.0
export CC="\"$(xcrun --find clang)\" -arch $clang_arch"
export CGO_CFLAGS="-isysroot \"$SDKROOT\" -mmacosx-version-min=13.0 -O2" CGO_LDFLAGS="-isysroot \"$SDKROOT\" -mmacosx-version-min=13.0"
version="${TAILSCALE_VERSION#v}"
if ! module="$("$go" mod download -json "tailscale.com@$TAILSCALE_VERSION")"; then
  echo "Could not download tailscale.com@$TAILSCALE_VERSION using Go $GO_VERSION." >&2
  exit 1
fi
source="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["Dir"])' <<< "$module")"
commit="$(python3 -c 'import json,sys; print(json.load(open(json.load(sys.stdin)["Info"])).get("Origin", {}).get("Hash", ""))' <<< "$module")"
stamps="-X tailscale.com/version.shortStamp=$version -X tailscale.com/version.longStamp=$version"
if [[ "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  stamps="$stamps -X tailscale.com/version.gitCommitStamp=$commit"
fi
mkdir -p "$GOBIN"
(cd "$source" && "$go" build -mod=readonly -buildvcs=false -trimpath -tags=ts_include_cli \
  -ldflags="-s -w $stamps" \
  -o "$GOBIN/tailscaled" ./cmd/tailscaled)
install -m 755 "$GOBIN/tailscaled" "$PREPROCESS_DIR/tailscaled"
mkdir -p "$PREPROCESS_DIR/tailscale-licenses"
install -m 644 "$source/LICENSE" "$source/licenses/tailscale.md" "$source/licenses/apple.md" "$PREPROCESS_DIR/tailscale-licenses/"
echo "Prepared Tailscale $TAILSCALE_VERSION for darwin/$GOARCH (Go $GO_VERSION)."
