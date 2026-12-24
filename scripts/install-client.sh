#!/usr/bin/env bash
set -euo pipefail

# One-line installer / updater for MacBook Air clients (downloads latest GitHub Release,
# installs to /Applications/MeshAudio.app, strips macOS quarantine, and launches).
#
# Usage on any MacBook Air:
#   curl -fsSL https://raw.githubusercontent.com/AndreyAkifyev/macbook-music-mesh/main/scripts/install-client.sh | bash

REPO="${MESHAUDIO_REPO:-AndreyAkifyev/macbook-music-mesh}"
URL="https://github.com/${REPO}/releases/latest/download/MeshAudio-arm64.zip"
INSTALL_DIR="${MESHAUDIO_INSTALL_DIR:-/Applications}"
TARGET_APP="${INSTALL_DIR}/MeshAudio.app"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/MeshAudioInstall.XXXXXX")"
trap 'rm -rf "${TMP_DIR}"' EXIT

echo "==> Закрываю старый MeshAudio (если запущен)..."
pkill -x MeshAudio 2>/dev/null || true
sleep 0.4

echo "==> Скачиваю последний релиз из ${REPO}..."
curl -fL --progress-bar "${URL}" -o "${TMP_DIR}/MeshAudio-arm64.zip"

echo "==> Распаковываю..."
ditto -x -k "${TMP_DIR}/MeshAudio-arm64.zip" "${TMP_DIR}"

if [[ ! -d "${TMP_DIR}/MeshAudio.app" ]]; then
    echo "ERROR: MeshAudio.app не найден внутри архива." >&2
    exit 1
fi

echo "==> Устанавливаю в ${TARGET_APP}..."
rm -rf "${TARGET_APP}"
mv "${TMP_DIR}/MeshAudio.app" "${TARGET_APP}"

echo "==> Снимаю карантин macOS (xattr -cr)..."
xattr -cr "${TARGET_APP}"

echo "==> Запускаю MeshAudio..."
open "${TARGET_APP}"
echo "Готово! MeshAudio обновлён и запущен."
