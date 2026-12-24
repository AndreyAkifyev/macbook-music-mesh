#!/usr/bin/env bash
set -euo pipefail

# Build MeshAudio.app, package dist/MeshAudio-arm64.zip + SHA256, and optionally
# publish a GitHub Release via `gh`.
#
# Usage:
#   ./scripts/release.sh 1.0.0            # build & zip locally
#   ./scripts/release.sh 1.0.0 --publish  # build, zip, tag v1.0.0, push & publish GitHub Release

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
DIST_DIR="${PROJECT_ROOT}/dist"

VERSION="${1:-1.0.0}"
VERSION="${VERSION#v}"
TAG="v${VERSION}"
PUBLISH=false
if [[ "${2:-}" == "--publish" ]]; then
    PUBLISH=true
fi

ZIP_PATH="${DIST_DIR}/MeshAudio-arm64.zip"
SHA_PATH="${ZIP_PATH}.sha256"

cd "${PROJECT_ROOT}"

echo "==> Building MeshAudio ${TAG}..."
APP_VERSION="${VERSION}" "${SCRIPT_DIR}/build-app.sh"

echo "==> Packaging ${ZIP_PATH} (preserving macOS bundle metadata via ditto)..."
rm -f "${ZIP_PATH}" "${SHA_PATH}"
ditto -c -k --sequesterRsrc --keepParent "${DIST_DIR}/MeshAudio.app" "${ZIP_PATH}"
(cd "${DIST_DIR}" && shasum -a 256 "MeshAudio-arm64.zip" > "${SHA_PATH}")

echo "Release archive ready:"
ls -lh "${ZIP_PATH}" "${SHA_PATH}"
cat "${SHA_PATH}"

if [[ "${PUBLISH}" == "true" ]]; then
    if ! command -v gh >/dev/null 2>&1; then
        echo "ERROR: GitHub CLI (gh) is required for --publish. Install with: brew install gh && gh auth login" >&2
        exit 1
    fi

    echo "==> Tagging ${TAG} and pushing..."
    if ! git rev-parse "${TAG}" >/dev/null 2>&1; then
        git tag -a "${TAG}" -m "MeshAudio ${TAG}"
    fi
    git push origin main --tags

    echo "==> Publishing GitHub Release ${TAG}..."
    if gh release view "${TAG}" >/dev/null 2>&1; then
        gh release upload "${TAG}" "${ZIP_PATH}" "${SHA_PATH}" "${DIST_DIR}/README_AIR.txt" --clobber
    else
        gh release create "${TAG}" "${ZIP_PATH}" "${SHA_PATH}" "${DIST_DIR}/README_AIR.txt" \
            --title "MeshAudio ${TAG}" \
            --generate-notes
    fi
    echo "==> Release ${TAG} published!"
fi
