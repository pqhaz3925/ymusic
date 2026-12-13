# Changelog · История изменений

[English](#english) · [Русский](#русский) · [GitHub Releases](https://github.com/pqhaz3925/ymusic/releases)

## English

### [2026.12.14](https://github.com/pqhaz3925/ymusic/releases/tag/2026.12.14) · Full-screen My Wave on Mac

- **Visualiser.** Press ⌘T or click the expand button in the player. The wave carries its motion and cover colours from Home into full screen. Press Space to pause or resume and Esc to exit.
- **Player controls.** Cover art, track information and controls stay visible by default. You can set them to fade after three seconds without pointer movement.
- **Frame pacing.** Full motion targets 60 fps. When the Mac gets warm, the player lowers the wave’s render resolution to maintain the frame rate.
- **Auto-pause.** Music pauses for sustained audio from other apps and resumes when the last source stops. The player respects manual pauses, skips short sounds and monitors output activity without recording audio. You can disable this in playback settings.

[Compare changes](https://github.com/pqhaz3925/ymusic/compare/2026.12.12...2026.12.14) · [Silent Mac recording, 15 seconds](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.14/my-wave-mac.mp4)

### [2026.12.12](https://github.com/pqhaz3925/ymusic/releases/tag/2026.12.12) · My Wave in motion

- **My Wave.** Cover colours flow through cloud-like folds. Bass moves the folds forward, the pigment follows with a slight delay and sharp percussion lights up the edges. A loud vocal pickup can prepare a transition, but the first heavy bass hit triggers the full reveal.
- **Timing.** Separate low and midrange onsets drive the lights. The visualiser uses playback timestamps and applies a small timing adjustment on Bluetooth outputs.
- **Queue.** Jump to a track within a wave and the station keeps refilling. Manually queued tracks stay separate from the station’s recommendations and feedback.
- **Offline sync.** Listening history and dislikes can wait for connectivity. Switching accounts clears pending work for the previous login. Late responses can no longer repopulate its cleared library cache.
- **Playback.** Retry stalled transfers, prioritise the current track over prefetching and renew connections after network changes. On Mac the player can recover after sleep or an audio output change.
- **Search and sign-in.** Both apps lead with the best match. iPhone search shows recent plays and distinguishes a failed request from an empty result. The iPhone sign-in sheet handles the Yandex OAuth redirect directly.
- **Development.** Added offline Swift regression tests and a command-line tool that exports analyser data or renders My Wave from a local audio file.

[Changes since 15 November](https://github.com/pqhaz3925/ymusic/compare/f608a21f553a7ee6623f60e81365de7d2e8caf2f...2026.12.12) · [Silent preview, 15 seconds](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.12/my-wave.mp4)

### 2026-11-15

- Added layered, audio-reactive movement to the [Metal backdrop](https://github.com/pqhaz3925/ymusic/commit/f608a21f553a7ee6623f60e81365de7d2e8caf2f).

### 2026-11-12

- Published the Rust core, native iPhone and Mac clients, screenshots and build scripts.

## Русский

### [2026.12.14](https://github.com/pqhaz3925/ymusic/releases/tag/2026.12.14) · Mac — «Моя волна» на весь экран

- **Визуализатор.** Нажмите ⌘T или кнопку со стрелками справа в плеере. Волна переходит с главной на весь экран, сохраняя движение и цвета обложки. Пробел управляет воспроизведением, Esc закрывает визуализатор.
- **Панель плеера.** Обложка, название трека и кнопки по умолчанию остаются на экране. В настройках можно включить скрытие через три секунды без движения мыши.
- **Плавность.** В полном режиме Metal выводит до 60 кадров в секунду. При умеренном нагреве Mac плеер снижает разрешение волны, чтобы сохранить частоту кадров.
- **Автопауза.** Музыка останавливается, когда в другом приложении звучит голосовое сообщение или видео, и продолжается после остановки последнего источника. Плеер учитывает ручную паузу, пропускает короткие сигналы и следит за активностью аудиовыходов без записи звука. Автопаузу можно отключить в настройках.

[Все изменения](https://github.com/pqhaz3925/ymusic/compare/2026.12.12...2026.12.14) · [Запись с Mac без звука, 15 секунд](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.14/my-wave-mac.mp4)

### [2026.12.12](https://github.com/pqhaz3925/ymusic/releases/tag/2026.12.12) · «Моя волна» в движении

- **«Моя волна».** Цвета обложки перетекают внутри облаков. Бас толкает складки вперёд, краска тянется за ними с небольшой задержкой, а перкуссия подсвечивает кромки. Если перед дропом вступает громкий вокал, волна раскрывается только с первым тяжёлым ударом баса.
- **Синхронизация.** Удары в низком и среднем диапазонах управляют разными бликами. Визуализация следует за позицией воспроизведения и учитывает дополнительную задержку Bluetooth.
- **Очередь.** Можно перейти к другому треку в очереди, и станция продолжит подбирать музыку. Плеер отличает добавленные вручную треки от рекомендаций станции.
- **Офлайн.** История прослушивания и дизлайки дожидаются восстановления связи. При смене аккаунта плеер отменяет отложенные действия предыдущего пользователя. Запоздалые ответы сервера больше не возвращают старые данные в очищенный кэш медиатеки.
- **Воспроизведение.** Плеер возобновляет зависшие загрузки, отдаёт приоритет текущему треку и обновляет соединения при смене сети. На Mac добавлено восстановление после сна и переключения аудиовыхода.
- **Поиск и вход.** На обеих платформах первым идёт лучшее совпадение. На iPhone появились недавно прослушанные треки в поиске и отдельное сообщение об ошибке запроса. Окно входа обрабатывает возврат из OAuth Яндекса.
- **Разработка.** Добавлены локальные тесты Swift и утилита для выгрузки данных анализатора и записи анимации по аудиофайлу.

[Изменения с 15 ноября](https://github.com/pqhaz3925/ymusic/compare/f608a21f553a7ee6623f60e81365de7d2e8caf2f...2026.12.12) · [Видео без звука, 15 секунд](https://github.com/pqhaz3925/ymusic/releases/download/2026.12.12/my-wave.mp4)

### 2026-11-15

- [Фон на Metal](https://github.com/pqhaz3925/ymusic/commit/f608a21f553a7ee6623f60e81365de7d2e8caf2f) разделён на слои, которые двигаются в такт музыке.

### 2026-11-12

- Опубликованы ядро на Rust, приложения для iPhone и Mac, скриншоты и скрипты сборки.
