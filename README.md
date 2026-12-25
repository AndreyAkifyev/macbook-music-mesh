<div align="center">

# 🔊 MeshAudio

**Синхронная беспроводная аудиосистема 2.1 / мультирум из нескольких MacBook**

[![macOS](https://img.shields.io/badge/macOS-13.0%2B%20(Client)%20%7C%2014.2%2B%20(Master)-0071e3?logo=apple&logoColor=white)](#требования)
[![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-arm64-black?logo=apple&logoColor=white)](#требования)
[![Swift](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](#сборка-и-тестирование)
[![License: MIT No Claude](https://img.shields.io/badge/License-MIT%20(No%20Claude)-orange.svg)](LICENSE)

*Превращает MacBook Pro + 1–3 MacBook Air в единую фазокогерентную 2.1 / стереосистему без виртуальных драйверов и внешних колонок.*

[Быстрая установка](#-быстрая-установка-и-обновление-на-macbook-air) • [Архитектура](#-архитектура) • [Авто 2.1](#-автоматическая-раскладка-авто-21) • [Автокалибровка](#-акустическая-автокалибровка-по-микрофону) • [Сборка](#-сборка-и-релизы)

</div>

---

## ⚡ Быстрая установка и обновление на MacBook Air

Выполните одну команду в Терминале на любом MacBook Air — скрипт сам закроет старую версию, скачает свежий релиз `MeshAudio-arm64.zip`, установит в `/Applications/MeshAudio.app`, снимет карантин `xattr -cr` и запустит приложение:

```bash
curl -fsSL https://raw.githubusercontent.com/AndreyAkifyev/macbook-music-mesh/main/scripts/install-client.sh | bash
```

> **Разрешения на MacBook Air (Колонка):** понадобится только системный запрос **«Локальная сеть»**. Ни микрофон, ни запись экрана/аудио, ни Accessibility на колонках не требуются.

---

## ✨ Возможности

| Возможность | Как реализовано |
| --- | --- |
| **Любой источник без драйверов** | Нативный CoreAudio Process Tap (`macOS 14.2+`) захватывает **весь системный звук** или **только выбранные приложения** (Spotify, YouTube, Apple Music), автоматически глушит незадержанный звук на Мастере и исключает сам MeshAudio (0 обратной связи, без BlackHole). |
| **Лёгкий поток для слабого Wi-Fi** | По умолчанию — нативный аппаратный **AAC-LC 256 кбит/с** (`AudioToolbox`) с пакетированием **42.7 мс** (~23 пакета/с, **в 6× меньше трафика**, чем PCM) и точной компенсацией priming delay (`< 1 мс`). Также доступен **PCM Lossless** (`40 мс` / `20 мс`). |
| **Авто-адаптация Wi-Fi** | Режимы **Видео (100 мс)**, **Музыка (350 мс)** и **Слабый Wi-Fi (500 мс)**. При просадках сети (повторные дропы/обрывы или высокий джиттер) буфер в режиме «Музыка» сам поднимается до `500 мс`. |
| **Акустика 2.1 и кроссовер** | Авто-раскладка ролей по моделям Mac + фазокогерентный кроссовер **Linkwitz-Riley 4-го порядка (24 дБ/окт, 80–220 Гц)** и мягкий лимитер (`-1 dBFS`). MacBook Air больше не захлёбывается басом. |
| **Интерактивная 2D-сцена** | Наглядная схема комнаты на Мастере: перетаскивание MacBook по зонам `L / Center / R`, дуги качества связи и дистанции после калибровки, точечный сонарный пинг поиска колонки (звук + вспышка экрана «Это я!»). |
| **Now Playing и экран колонки** | Автоопределение трека (Spotify, Яндекс Музыка в браузерах, YouTube Music, Apple Music) с передачей сжатой обложки `128×128 JPEG`, ambient-подсветкой, режимом **«Вечеринка»**, мини-картой комнаты («Вы здесь») и 18 fps Canvas-визуализатором (`0 fps` при скрытии окна). |
| **Микрофонная автокалибровка** | За 5–8 секунд измеряет реальную задержку каждой колонки логарифмическим свипом `400–4000 Гц` + **Band-Limited GCC-PHAT** (устойчиво к кондиционеру, шуму, голосам и эху стен) и сводит все Mac с точностью `0.1 мс`. |
| **Замок громкости (`F11/F12`)** | Клавиши громкости и Mute на Мастере синхронно управляют **всеми** Air, блокируя случайные нажатия на слейвах и восстанавливая их исходную громкость при выходе. В режиме Broadcast-only клавиши Мастера автоматически освобождаются для работы. |
| **Поиск по Wi-Fi и AWDL** | Bonjour (`_meshaudio._tcp`) с `includePeerToPeer = true` (работает по локальной сети и через Apple Wi-Fi Direct), ручной ввод `IP:порт` и автопереподключение с мягким 50 мс fade-in. |
| **Диагностика и логи** | Окно **«Диагностика»** (живой CPU, RAM, нагрев, TX кбит/с, интерфейс `AWDL`/`Wi-Fi`, RTT/jitter/drops/underruns), ротируемый лог `~/Library/Logs/MeshAudio/meshaudio.log` и кнопка копирования отчёта. |

---

## 🧭 Архитектура

```mermaid
flowchart LR
    subgraph Master["Мастер (MacBook Pro, macOS 14.2+)"]
        Apps["Spotify / YouTube / выбранные apps"] --> Tap["CoreAudio Process Tap\n(mutedWhenTapped)"]
        Tap --> Local["Локальный CoreAudioPlayer\n+ Linkwitz-Riley DSP"]
        Tap --> Enc["AAC-LC 256 кбит/с (42.7 мс)\nили PCMBatcher (40 мс)"]
        Enc --> Srv["MeshServer TCP\n(изолированные очереди)"]
        UDP_S["UDP SNTP Echo"]
    end

    subgraph Airs["Колонки (1–3 MacBook Air, macOS 13+)"]
        Cli["MeshClient TCP\n+ Auto-Reconnect"] --> Dec["AACDecoder (AudioToolbox)"]
        Dec --> RB["JitterRingBuffer\n(Hermite Resampler + PI)"]
        UDP_C["UDP SNTP Filter"] --> RB
        RB --> DSP["Linkwitz-Riley 24 дБ/окт\n(HPF 140 Гц / L / R / Limiter)"]
        DSP --> Out["CoreAudio HAL Output\n+ Volume Lock"]
    end

    Srv -- "Bonjour + AWDL / Wi-Fi" --> Cli
    UDP_S <-- "UDP 2–4 Гц" --> UDP_C
```

---

## 🎚 Автоматическая раскладка (Авто 2.1)

По умолчанию `AutoLayoutPlanner` определяет модели подключённых MacBook и сам распределяет роли:

| Конфигурация | MacBook Pro (Мастер) | MacBook Air #1 | MacBook Air #2 | MacBook Air #3 |
| --- | --- | --- | --- | --- |
| **1 Pro + 2 Air (Авто 2.1)** | **Саб + Центр** (`< 140 Гц` + центр `-6 дБ`) | **Левый** + HPF `140 Гц` | **Правый** + HPF `140 Гц` | — |
| **1 Pro + 3 Air** | **Саб + Центр** | **Левый** + HPF `140 Гц` | **Правый** + HPF `140 Гц` | **Полный** + HPF `140 Гц` |
| **1 Pro + 1 Air** | **Левый + моно-бас** | **Правый** + HPF `140 Гц` | — | — |
| **Мастер молчит + 2 Air** | *(Broadcast-only)* | **Левый** (без HPF) | **Правый** (без HPF) | — |

Также доступны ручные пресеты (**«Система 2.1»**, **«Стерео + Бас»**, **«Все полные»**, **«Ручной»**) и тонкая подстройка частоты кроссовера (`80–220 Гц`), гейна (`-24…+6 дБ`) и задержки (`±100 мс`) для каждой колонки.

---

## 🎙 Акустическая автокалибровка по микрофону

1. Подключите 1–3 MacBook Air (минимум 2 активные колонки).
2. Поставьте главный MacBook ближе к зоне прослушивания и нажмите **«Автокалибровка (микрофон)»** на панели Мастера (или в `MenuBarExtra`).
3. За 5–8 секунд MeshAudio:
   - замерит фоновый шум комнаты (`Тихо / Умеренный шум / Шумно`) и автоматически подберёт громкость сигнала;
   - по очереди проиграет 3 логарифмических свипа (`400–4000 Гц`, `350 мс`) на каждой колонке (временно обходя кроссовер, чтобы точно откалибровать и сабвуфер);
   - отфильтрует низкочастотный гул (`350–4500 Гц`), отсеет отражения стен (алгоритм первого прихода) и импульсные помехи (консенсус 3 попыток);
   - выставит самой дальней/медленной колонке `0.0 мс`, а остальным — точный сдвиг `T_max − T_i`.
4. При желании одним кликом **«Откатить задержки»** можно вернуть прежние значения.

---

## 📋 Требования

- **Мастер (передача звука):** macOS 14.2+ (Apple Silicon)
- **Колонка / Клиент (приём звука):** macOS 13.0+ (Apple Silicon)
- **Для сборки из исходников:** Apple Command Line Tools (Xcode не требуется)

---

## 🛠 Сборка и релизы

```bash
# Отладочная сборка (0 предупреждений)
swift build -Xswiftc -warnings-as-errors

# Запуск всех 244 unit-, integration- и E2E-тестов
swift test -Xswiftc -warnings-as-errors -Xswiftc -F -Xswiftc /Library/Developer/CommandLineTools/Library/Developer/Frameworks

# Сборка dist/MeshAudio.app (release, arm64 + иконка + ad-hoc подпись)
./scripts/build-app.sh

# Сборка релизного архива dist/MeshAudio-arm64.zip + SHA256
./scripts/release.sh 1.1.0

# Автоматическая публикация тега и GitHub Release (требует `gh auth login`)
./scripts/release.sh 1.1.0 --publish
```

---

## 📁 Структура проекта

```text
Sources/
├── MeshCore/       # Модели, протокол TCP/UDP, часы, ClockSynchronizer, JitterRingBuffer,
│                   # Linkwitz-Riley DSP, AcousticCalibrator (GCC-PHAT), AutoLayoutPlanner, StageLayoutEngine, MeshLogger
├── MeshNet/        # MeshServer, MeshClient, Bonjour + AWDL MeshBrowser, NetworkPathInfo
├── MeshAudioIO/    # ProcessTapCapture, PCMChunker, AACAudioCodec, PCMBatcher, NowPlayingDetector, ArtworkProcessor,
│                   # CoreAudioPlayer, MicrophoneRecorder, SystemVolumeController, SleepPreventer
└── MeshAudioApp/   # SwiftUI-интерфейс (Master/Client/SpatialStage/Diagnostics/MenuBarExtra), MeshCoordinator, TelemetryStore
Tests/              # 244 теста (MeshCoreTests, MeshAudioIOTests, MeshNetTests, MeshAudioAppTests + 2.1 PCM/AAC E2E)
scripts/            # build-app.sh, generate-icon.swift, release.sh, install-client.sh
```

## 📄 Лицензия

[MIT (No Claude Edition)](LICENSE)
