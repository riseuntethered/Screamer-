# Screamer

Go live on many platforms at once with one tap, from an Android phone. No stream keys to copy, no laptop.

Founder: Pius Mukisa (Kampala, Uganda). Built entirely from a phone, so everything is built in the cloud.

## For an AI reading this repo

Start here, then open `main.dart`. The whole Flutter app is ONE file. Search it by the names below.
There is no compiler on the founder's side: every change is uploaded to GitHub and built by GitHub Actions. Keep changes small and check bracket balance carefully.

## What the app does

- Sign in with Google.
- Connect platforms: YouTube, Kick, Twitch (working). Rumble (key rejected, unresolved). X, Facebook, Instagram, LinkedIn, TikTok (parked, platform access issues).
- Go Live: the phone camera streams once; a relay copies it to every selected platform.
- Live screen (TikTok style): camera full screen, chat on top, side buttons (mic, flip, mark moment, battery saver, more, clean view).
- Live tools: question queue, poll across all chats, giveaway picker, spam shield, pinned message, milestone cheers.
- Insights: my numbers, viewers per platform, streaks, stream log.

## How streaming works ("Local mode")

1. The app (plugin `apivideo_live_stream`) sends RTMP to `rtmp://127.0.0.1:1935/live/screamer` on the same phone.
2. Termux on the phone runs a script (downloaded from the server at `/local.sh`) that starts `ffmpeg`.
3. ffmpeg listens on port 1935 and forwards to every platform with the `tee` muxer (one upload per platform).
4. A burned-in watermark badge ("Streaming from Screamer") is added by ffmpeg when `WATERMARK_ON` is true on the server.

Stream keys are held encrypted on the server (AES-256-GCM) and fetched by the Termux script with a short claim code. They are never shown in the app.

## Backend (not in this repo)

Node.js + Express on Ample (`https://unsx52uzj2q9.ample.run`), Neon Postgres, Google login, encrypted token vault, OAuth for Kick and Twitch, chat polling endpoints (`/chat`, `/api/chat/reply`), stats, `/local.sh`, `/local/claim`, `/local/watermark.png`.
The server source lives in the founder's Ample workspace. It can be added to the repo on request.

## Files in this repo

- `main.dart` - the entire app.
- `pubspec.yaml` - dependencies.
- `debug.keystore` - signing key for test builds (keeps Google Sign-In working across builds).
- `icon.png` - app icon source (1024 x 1024).
- `.github/workflows/build-apk.yml` - builds a debug APK on GitHub Actions (artifact `screamer-apk`). Needs the secret `GOOGLE_WEB_CLIENT_ID`.

## Map of main.dart (search for these names)

- `appVersion` - current version string.
- `Api.call(method, path, body)` - all server requests.
- `AppPrefs` - local saved settings (secure storage). Includes `audioConfig()` (Standard / Clear voice) and `videoConfig()` (quality).
- `Gate` - login gate. `AccountScreen` - account, quality, sound settings.
- Go Live screen state class (very large): `tallStage()` (TikTok-style layout), `liveOverlays()`, `chatOverlay()`, `chatInput()`, `fetchChat()`, `trackChat()`, `healthNow`, `troubleshoot()`, `livePanel()`, `toolsCard()`, `startPoll()`, `startGiveaway()`, `showQuestions()`.
- `myNumbersCard()` - totals, this week, streak. `fmtHM()` - hours and minutes text.
- `PlatformLogo`, `GlowCard`, `SurfaceCard` - shared widgets (platform logos are coloured look-alikes, not official artwork).
- Platforms page, Insights page, Chat tab, Settings, Debug/diagnostics.

## Known problems

- Sound on Twitch/Kick reported irritating or inaudible. Setting "Clear voice" (Account page) is the current test. Unproven.
- Rumble rejects the saved stream key.
- Watermark is proven on the server only, not yet confirmed on the phone.
- Version 29+ TikTok-style screen froze in an earlier version; fix unproven for long streams.
- TikTok LIVE access is approved but needs a computer to get the key.

## Rules the founder cares about

- Never claim something works unless it was proven. Say "unproven" or "I don't know".
- Free options first. Do not make any platform signup a blocker.
- One step at a time, plain language, complete copy-paste files.
- Never print secrets or stream keys.
