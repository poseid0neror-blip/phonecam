# PhoneCam — iPhone как веб-камера для конференций (без платных приложений)

## Как это работает
1. **iPhone** снимает через нативное приложение (AVFoundation + VideoToolbox, H.264 720p30)
   и шлёт поток по Wi-Fi на ПК: TCP, `[4 байта BE длина][H.264 Annex-B access unit]`, порт **7777**.
2. **PhoneCam.Receiver** (.NET 10) принимает поток, декодирует через bundled ffmpeg в NV12
   и пишет кадры напрямую в shared-memory очередь OBS Virtual Camera
   (`OBSVirtualCamVideo`, порт протокола `shared-memory-queue.c` из obs-studio).
3. Конференции (Zoom/Teams/Hangouts) выбирают устройство **"OBS Virtual Camera"** —
   OBS-приложение при этом запускать не нужно, нужен только установленный OBS (фильтр зарегистрирован).

## Запуск на ПК
```
dotnet run --project src/PhoneCam.Receiver            # ждать iPhone на tcp://<ip ПК>:7777
dotnet run --project src/PhoneCam.Receiver -- --test  # тест-паттерн вместо телефона
dotnet run --project src/PhoneCam.Receiver -- --peek  # диагностика очереди
```
ffmpeg лежит в `tools/ffmpeg/bin/ffmpeg.exe` (gyan.dev essentials 9.1).

## Статус
- [x] ПК-сторона: приёмник + OBS Virtual Camera, проверено end-to-end
      (ffmpeg dshow снял кадр с вирт-камеры — тест-паттерн пришёл)
- [x] iOS-приложение (Swift, AVFoundation + VideoToolbox + TCP sender) — код написан
- [x] Сборка IPA через GitHub Actions (бесплатный macOS-раннер, публичный репо) — workflow
- [ ] Публикация репо на GitHub + первый прогон сборки (нужен аккаунт GitHub)
- [ ] Установка/продление подписи: AltServer+AltStore или Sideloadly на этом же ПК (бесплатный Apple ID)

## Замечания
- Не нажимать "Start Virtual Camera" в OBS — очередь создаёт наш приёмник; при занятой
  очереди он сообщит ошибкой.
- При первом запуске Windows Firewall спросит про порт 7777 — разрешить (частная сеть).
