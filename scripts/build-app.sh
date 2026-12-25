#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DIST_DIR="${PROJECT_ROOT}/dist"
APP_NAME="MeshAudio"
APP_VERSION="${APP_VERSION:-1.1.3}"
APP_BUNDLE="${DIST_DIR}/${APP_NAME}.app"
README_AIR_PATH="${DIST_DIR}/README_AIR.txt"

STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/MeshAudioBuild.XXXXXX")"
trap 'rm -rf "${STAGE_DIR}"' EXIT

STAGED_APP="${STAGE_DIR}/${APP_NAME}.app"
CONTENTS_DIR="${STAGED_APP}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"
RESOURCES_DIR="${CONTENTS_DIR}/Resources"
PLIST_PATH="${CONTENTS_DIR}/Info.plist"
ICON_PATH="${RESOURCES_DIR}/AppIcon.icns"

cd "${PROJECT_ROOT}"

echo "==> [1/6] Building ${APP_NAME} (release, arm64)..."
swift build -c release --arch arm64 --product MeshAudioApp -Xswiftc -warnings-as-errors

BIN_DIR="$(swift build -c release --arch arm64 --show-bin-path)"
BUILT_BINARY="${BIN_DIR}/MeshAudioApp"

if [[ ! -x "${BUILT_BINARY}" ]]; then
    echo "ERROR: Expected release binary not found at ${BUILT_BINARY}" >&2
    exit 1
fi

echo "==> [2/6] Assembling staged ${APP_NAME}.app..."
mkdir -p "${MACOS_DIR}" "${RESOURCES_DIR}"

cp "${BUILT_BINARY}" "${MACOS_DIR}/${APP_NAME}"
chmod +x "${MACOS_DIR}/${APP_NAME}"
printf 'APPL????' > "${CONTENTS_DIR}/PkgInfo"

# Remove any build-machine CommandLineTools rpath entries so the shipped bundle has no
# references to developer-only paths on MacBook Air clients.
while IFS= read -r clt_rpath; do
    if [[ -n "${clt_rpath}" ]]; then
        install_name_tool -delete_rpath "${clt_rpath}" "${MACOS_DIR}/${APP_NAME}"
    fi
done < <(otool -l "${MACOS_DIR}/${APP_NAME}" | awk '/cmd LC_RPATH/{f=1} f && /path \/Library\/Developer\//{print $2; f=0}')

echo "==> [3/6] Generating AppIcon.icns..."
swift "${SCRIPT_DIR}/generate-icon.swift" "${ICON_PATH}"

echo "==> [4/6] Writing Info.plist (version ${APP_VERSION})..."
cat > "${PLIST_PATH}" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>MeshAudio</string>
    <key>CFBundleDisplayName</key>
    <string>MeshAudio</string>
    <key>CFBundleIdentifier</key>
    <string>com.meshaudio.app</string>
    <key>CFBundleExecutable</key>
    <string>MeshAudio</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${APP_VERSION}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.music</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSAudioCaptureUsageDescription</key>
    <string>MeshAudio использует захват системного аудио, чтобы синхронно передавать музыку на другие MacBook.</string>
    <key>NSMicrophoneUsageDescription</key>
    <string>MeshAudio использует встроенный микрофон на Мастере для автоматической акустической калибровки задержек колонок.</string>
    <key>NSAppleEventsUsageDescription</key>
    <string>MeshAudio запрашивает название текущего трека у Spotify или браузера (Яндекс Музыка), чтобы красиво отображать его на подключённых MacBook.</string>
    <key>NSLocalNetworkUsageDescription</key>
    <string>MeshAudio использует локальную сеть и Wi-Fi Direct (AWDL) для поиска MacBook и синхронного воспроизведения музыки.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_meshaudio._tcp</string>
    </array>
</dict>
</plist>
EOF

plutil -lint "${PLIST_PATH}"
plutil -extract NSMicrophoneUsageDescription raw "${PLIST_PATH}" > /dev/null
plutil -extract NSAppleEventsUsageDescription raw "${PLIST_PATH}" > /dev/null

echo "==> [5/6] Ad-hoc signing, verifying binary compatibility, and installing ${APP_BUNDLE}..."
codesign --force --deep --sign - "${STAGED_APP}"
codesign --verify --deep --strict --verbose=2 "${STAGED_APP}"

# Verify macOS 13.0 deployment target, system-only library links, and weak-imported CATapDescription
if ! otool -l "${MACOS_DIR}/${APP_NAME}" | grep -A 3 LC_BUILD_VERSION | grep -q "minos 13.0"; then
    echo "ERROR: Expected LC_BUILD_VERSION minos 13.0 in ${MACOS_DIR}/${APP_NAME}" >&2
    exit 1
fi
if otool -L "${MACOS_DIR}/${APP_NAME}" | grep -q "/Library/Developer/"; then
    echo "ERROR: Binary links against CommandLineTools framework/library!" >&2
    otool -L "${MACOS_DIR}/${APP_NAME}" >&2
    exit 1
fi
if ! dyld_info -imports "${MACOS_DIR}/${APP_NAME}" | grep -q "_OBJC_CLASS_\$_CATapDescription \[weak-import\]"; then
    echo "ERROR: _OBJC_CLASS_\$_CATapDescription must be weak-imported for macOS 13 compatibility!" >&2
    exit 1
fi

mkdir -p "${DIST_DIR}"
rm -rf "${APP_BUNDLE}"
mv "${STAGED_APP}" "${APP_BUNDLE}"
codesign --verify --deep --strict "${APP_BUNDLE}"

echo "==> [6/6] Writing ${README_AIR_PATH}..."
cat > "${STAGE_DIR}/README_AIR.txt" <<'EOF'
MeshAudio — инструкция для MacBook Air (Колонка / Клиент)
==========================================================

1. Передача приложения по AirDrop
   Отправьте файл MeshAudio.app с основного MacBook Pro на MacBook Air по AirDrop
   (приложение сохранится в папку «Загрузки» — ~/Downloads/MeshAudio.app).
   При желании перетащите MeshAudio.app в «Программы» (/Applications).

2. Первый запуск (обход карантина macOS для неподписанного приложения)
   Так как приложение собрано локально с ad-hoc подписью, при первом открытии
   macOS Gatekeeper может показать предупреждение.

   Способ А (быстрый — через Терминал):
     xattr -cr ~/Downloads/MeshAudio.app
     open ~/Downloads/MeshAudio.app

   (Если перенесли в /Applications, выполните: xattr -cr /Applications/MeshAudio.app)

   Способ Б (через интерфейс macOS):
     1) Попробуйте открыть MeshAudio.app двойным кликом и нажмите «Готово» / «ОК».
     2) Откройте: Системные настройки → Конфиденциальность и безопасность.
     3) Пролистайте вниз до раздела «Безопасность» и нажмите «Всё равно открыть»
        рядом с сообщением о MeshAudio.

3. Подключение к Мастеру (MacBook Pro)
   1) При запросе разрешите доступ к локальной сети (Local Network).
   2) Убедитесь, что Wi-Fi включён (работает и через общий роутер, и напрямую
      через Wi-Fi Direct / AWDL без роутера).
   3) В окне MeshAudio выберите режим «Колонка (Клиент)».
   4) Нажмите на найденный MacBook Pro в списке (или введите IP:порт вручную
      с экрана Мастера).
   5) Роль (Левый / Правый канал + HPF 140 Гц) и синхронизация часов настроятся
      автоматически!
   6) Системная громкость (F11/F12) на MacBook Air автоматически синхронизируется
      и блокируется Мастером; при отключении или выходе из MeshAudio исходный
      уровень громкости возвращается обратно.
EOF
mv "${STAGE_DIR}/README_AIR.txt" "${README_AIR_PATH}"

echo ""
echo "Done! Bundle ready at: ${APP_BUNDLE}"
file "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
