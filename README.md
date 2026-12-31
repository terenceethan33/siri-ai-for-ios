# SiriAI (Rootful & Rootless | iOS 15.0 – 16.x)

An open-source iOS jailbreak tweak for **Rootful (`iphoneos-arm`)** and **Rootless (`iphoneos-arm64`)** that adds **Gemini** or **ChatGPT (Paid) (beta)** answers to Siri, configurable in **Settings → SiriAI**.

## Compatibility
- **Rootful (`iphoneos-arm`):** palera1n rootful, Hackt1vator, checkra1n, meowbrek2 (`arm64` / `arm64e`)
- **Rootless (`iphoneos-arm64`):** Dopamine, palera1n rootless (`arm64` / `arm64e`, ElleKit)
- **iOS Versions:** `15.0` through `16.x` (including **15.8.5 – 15.8.8**)

## Features
- **2 AI Providers:**
  - **Gemini:** Supports Gemini 3.x & 4.x models with configurable thinking levels (models below 3.0 are blocked).
  - **ChatGPT (Paid) (beta):** Use your own paid OpenAI API key (`gpt-4.1`, `gpt-4.1-mini`, `gpt-4o`, `gpt-4o-mini`, `o4-mini`).
- **Classic Siri + AI:** Keeps Siri's native response box in place, blank while Gemini or ChatGPT is working and filled with the AI answer when it arrives. Suppresses Siri's extra native result cards during the AI response; classic Siri text is restored if the AI request fails. Includes **Open SiriAI (Orb + Chat)** in Settings.
- **Safe Setup:** Siri remains available when the selected AI provider is not configured or cannot answer.
- **Voice Output & Quick Toggles:** Speaks replies via `AVSpeechSynthesizer`, with **Always Ask AI**, **Use Classic Siri**, and **Allow Cellular Data** toggles.
- **Stop Codes:** `SIRIAI_*` codes help troubleshoot online provider errors.
- **Automated `.deb` Builds & APT Repo:** GitHub Actions compiles both Rootful (`iphoneos-arm`) and Rootless (`iphoneos-arm64`) `.deb` packages and publishes releases to `https://terenceethan33.github.io`.

## Build Manually (Theos)

**Rootful (`iphoneos-arm`):**
```bash
make clean package FINALPACKAGE=1

