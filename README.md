# SiriAI (Rootful & Rootless | iOS 15.0 – 16.x)

An open-source iOS jailbreak tweak for **Rootful (`iphoneos-arm`)** and **Rootless (`iphoneos-arm64`)** that replaces Apple Siri with **Gemini**, **ChatGPT (Paid) (beta)**, or offline **Local AI** (`llama.cpp` + `whisper.cpp`), configurable in **Settings → SiriAI**.

## Compatibility
- **Rootful (`iphoneos-arm`):** palera1n rootful, Hackt1vator, checkra1n, meowbrek2 (`arm64` / `arm64e`)
- **Rootless (`iphoneos-arm64`):** Dopamine, palera1n rootless (`arm64` / `arm64e`, ElleKit)
- **iOS Versions:** `15.0` through `16.x` (including **15.8.5 – 15.8.8**)

## Features
- **3 AI Providers:**
  - **Gemini:** Supports Gemini 3.x & 4.x models with configurable thinking levels (models below 3.0 are blocked).
  - **ChatGPT (Paid) (beta):** Use your own paid OpenAI API key (`gpt-4.1`, `gpt-4.1-mini`, `gpt-4o`, `gpt-4o-mini`, `o4-mini`).
  - **Local AI (beta):** Offline inference via bundled `siriai-llama-server` (`llama.cpp`) and `siriai-whisper-cli` (`whisper.cpp`).
- **Siri Replacement + Orb & Chat:** Replaces Siri's platter with a frosted response card and includes **Open SiriAI (Orb + Chat)** inside Settings.
- **Safe Setup:** Apple Siri stays in control until the selected AI provider has the required API key and a supported Gemini model.
- **Voice Output & Quick Toggles:** Speaks replies via `AVSpeechSynthesizer`, with **Always Ask AI**, **Use Classic Siri**, and **Allow Cellular Data** toggles.
- **Files Installed & Stop Codes:** Built-in file manager (swipe to delete models) plus Windows-style `SIRIAI_*` stop codes for online and local troubleshooting.
- **Automated `.deb` Builds & APT Repo:** GitHub Actions compiles both Rootful (`iphoneos-arm`) and Rootless (`iphoneos-arm64`) `.deb` packages and publishes releases to `https://terenceethan33.github.io`.

## Build Manually (Theos)

**Rootful (`iphoneos-arm`):**
```bash
make clean package FINALPACKAGE=1

