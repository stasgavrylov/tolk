<img src="Resources/AppIcon.svg" width="96" height="96" alt="Tolk app icon">

# Tolk

A small macOS app for translating text and finding the right phrase. It uses your ChatGPT subscription, so you don't need an OpenAI API key.

![Tolk translating a Ukrainian sentence into Dutch](docs/screenshots/translate.png)

Type on the left, or paste or drop an image. The translation appears on the right as you write. Switch between Auto, Formal, and Informal tone above the translation, swap languages, or select a phrase to see alternatives. Pick a replacement and Tolk adjusts the rest of the sentence to fit. Narrow the window to stack the panes vertically and pin it on top beside another app.

When you know what you mean but can't find the words, switch to **Find a phrase**. Describe the situation in any language, choose Auto, Formal, Informal, or Idiom style, and get natural expressions with usage notes and literal back-translations. Move through results with ↑ and ↓, press ↩ to copy a current result, or press ⌘T (when not assigned to another action) to open a phrase in Translate.

![Find a phrase suggesting Dutch expressions for being happy for someone](docs/screenshots/phrase-finder.png)

## What else it does

- Detects the source language and reads text from pasted or dropped images locally with Apple Vision before translating. Ukrainian, English, and Dutch are enabled by default; add other languages in Settings.
- Keeps a searchable local translation history. Open it with ⌘Y, move through entries with ↑ and ↓, press ↩ to restore, or star, delete, and pause recording.
- Rebindable hotkeys cover translation, phrase finding, language-pair switching, suggestions, copying, and history. Optional global shortcuts translate selected text in other apps or replace it in place.
- Fixes punctuation in selected text with ⌃⌥⌘P, without translating it.
- Lets you choose separate models and reasoning levels for translation and phrase suggestions.
- Shows local token counts in Settings → AI → Usage, including input, output, and per-model totals when the service reports them.
- Supports light and dark appearances, a Keep on Top pin toggle, a menu-bar icon, and hiding the Dock icon.

## Download

[Download Tolk.dmg](https://github.com/stasgavrylov/tolk/releases/latest/download/Tolk.dmg) for Apple silicon Macs running macOS 26 or later. Open the disk image and drag Tolk to Applications.

Release builds are ad-hoc signed, not notarized, so macOS may block the first launch. If it says the developer can't be verified, only proceed if you trust this download:

1. Open **System Settings → Privacy & Security** after the blocked launch.
2. Click **Open Anyway**.
3. Confirm **Open**.

## Build from source

You need **macOS 26 or later**, **Xcode 26 or later** with Swift 6.2+, and a ChatGPT account with Codex access, such as Plus or Pro. Building needs an internet connection to fetch the [KeyboardShortcuts](https://github.com/sindresorhus/KeyboardShortcuts) dependency.

1. Install Xcode and open it once to finish setup. Check that your terminal uses its toolchain:

   ```sh
   xcode-select -p
   swift --version
   ```

   If the developer path points to `/Library/Developer/CommandLineTools`, select Xcode instead (adjust the path if you installed it elsewhere):

   ```sh
   sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer
   ```

2. Clone the repository:

   ```sh
   git clone https://github.com/stasgavrylov/tolk.git
   cd tolk
   ```

3. Build the app:

   ```sh
   scripts/build.sh
   ```

   This makes a release build at `build/Tolk.app`. The script uses the first available Apple Development signing identity, or ad-hoc signing if you don't have one. A paid Apple Developer account isn't required to build locally. A stable signing identity helps preserve Keychain and Accessibility permissions across rebuilds.

4. Open it:

   ```sh
   open build/Tolk.app
   ```

For a debug build, use `scripts/build.sh debug`. To install in `/Applications`, use `scripts/build.sh release --install`. **The install command quits a running Tolk and replaces any existing `/Applications/Tolk.app`.** Local builds aren't notarized.

To make a disk image after building, run `scripts/package-dmg.sh`. It writes `build/Tolk.dmg` with the app and an Applications shortcut.

## Sign in

Open Settings → AI → **Sign in with ChatGPT** and finish the browser login. If the browser can't return to Tolk, paste the final redirect URL into the field in Settings. Login uses local port `1455`, which can conflict with a Codex CLI login running at the same time.

Tolk uses the ChatGPT sign-in flow and service endpoint used by Codex. It isn't an official OpenAI app. Access depends on your plan, and changes to the service may break it. There is no API-key provider or offline translation mode.

## Shortcuts

| Action | Default |
|---|---|
| Translate / Find phrases | ⌘↩ |
| Switch Translate / Find a phrase | ⌘K |
| Swap languages and translate again | ⇧⌘S |
| Quick language pairs | ⌘1…⌘9 |
| Alternative translations | ⌘E |
| Copy translation | ⇧⌘C |
| History | ⌘Y |
| Fix punctuation in selected text (global) | ⌃⌥⌘P |

Press ⌘E to see alternative translations of the full text without selecting anything (pick with ↑/↓ + ↩ or 1–9, close with ⎋). Selecting a word or short phrase in the translation with the mouse opens phrase alternatives. In Find a phrase, ⌘↩ stops a running search; translation-only commands are disabled. History takes you back to Translate.

Punctuation correction uses the translation model and keeps the text in its original language. It's for natural-language text, not a code formatter. It doesn't change translation drafts or add to translation history. In-place actions need macOS to identify the original selected text and range. If Tolk can't verify that selection, it won't paste.

Rebind or clear shortcuts in Settings → Shortcuts. Other global shortcuts and the optional double-copy trigger are off by default. Selection-reading actions need Accessibility permission; normal translation in the app doesn't. Tolk skips fields macOS identifies as secure. Translate selection only works in apps that expose selected text through Accessibility; it never simulates Copy. If Tolk can't safely back up the clipboard, such as when it contains a pending file copy, it won't paste in place.

## Your data

Text you submit goes to OpenAI for translation, phrase suggestions, or punctuation correction. Pasted and dropped images stay on your Mac; Apple Vision reads their text locally and Tolk sends only the recognized text when you translate. Tolk saves sign-in credentials in macOS Keychain and translation history locally on your Mac. You can pause or clear history in the app.

Usage stats cover Tolk requests on this Mac across signed-in accounts. Recording starts with this version; it doesn't recover earlier usage. These counts aren't account-wide billing, remaining quota, or dollar estimates.

The usage store keeps daily model/count totals, not text or credentials. Some requests, including stopped ones, may not report tokens; the UI labels missing and partial reports. Clearing translation history doesn't reset usage.

## Development

Run the core and native-window tests with:

```sh
swift test
```

The native tests use an offline provider, isolated settings, and in-memory stores. They don't need a ChatGPT login, register global hotkeys, or make their windows key.

[GitHub Actions](https://github.com/stasgavrylov/tolk/actions/workflows/build.yml) runs the non-UI tests and checks the mounted DMG. CI skips native-window tests. CI downloads expire after seven days; published releases don't.

To publish a release, push a `v` tag matching `CFBundleShortVersionString` in `Resources/Info.plist`, such as `v1.0` for version `1.0`. The release job resumes interrupted drafts but refuses to overwrite an existing public release. Use a new version tag for a new public build.

To capture test-window screenshots, run:

```sh
TOLK_UI_EVIDENCE_DIR=/tmp/tolk-ui swift test --filter NativeInterfaceTests
```

Screenshot capture needs existing Screen Recording permission and fails without prompting if it isn't available. These checks don't establish VoiceOver or Full Keyboard Access support.

The app lives in `Sources/Tolk`; shared translation, authentication, history, and usage code lives in `Sources/TolkCore`. See [the product spec](docs/SPEC.md) for behavior.

<details>
<summary>Local developer tools</summary>

`swift run TolkSmoke [model] [effort]` makes a live request using an existing Pi login at `~/.pi/agent/auth.json`. It reads that file without refreshing or writing credentials. This is optional and isn't part of the test suite.

Build the debug app with `scripts/build.sh debug` to use these tools. Release builds exclude them. Debug and release builds both write `build/Tolk.app`; rebuild with `scripts/build.sh release` before packaging a DMG.

`TOLK_DEV_PI_TOKEN=1` uses the developer login and separate translation settings, history, and usage stores. Global shortcut bindings are shared with normal launches. `TOLK_DEV_BACKGROUND=1` keeps the debug app from taking focus.

`TOLK_DEV_SECRET` (at least 16 characters) enables the distributed-notification command channel. Other processes in the same login session can observe the secret and command arguments. Use a trusted session, synthetic text, and a dedicated secret, not a password or API token. When the channel is enabled, the app logs keystrokes and writes `tolk-dev-state.json` in the per-user temporary directory. The file can contain source text, translations, recent history, and errors.

</details>
