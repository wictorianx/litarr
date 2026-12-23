#!/usr/bin/env bash
# scripts/download.sh — download the latest tg_upload_stream binary for your arch
# Usage: ./scripts/download.sh [arm64|x64]   (defaults to auto-detect)
set -euo pipefail

REPO="wictorianx/litarr"
TAG="latest"

ARCH="${1:-}"
if [ -z "$ARCH" ]; then
  case "$(uname -m)" in
    aarch64|arm64) ARCH="arm64" ;;
    x86_64|amd64)  ARCH="x64" ;;
    armv7l|armv6)  echo "error: 32-bit ARM not supported"; exit 1 ;;
    *)             echo "error: unknown architecture $(uname -m)"; exit 1 ;;
  esac
fi

ASSET="tg_upload_stream-${ARCH}"
URL="https://github.com/${REPO}/releases/download/${TAG}/${ASSET}"
OUT="tg_upload_stream"

echo "Downloading ${ASSET} from ${REPO}@${TAG} ..."
curl -fsSL -o "$OUT" "$URL"
chmod +x "$OUT"
echo "Done: ./$OUT"
