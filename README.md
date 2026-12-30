# Harit Keyboard — iOS custom keyboard

Native iOS keyboard app (SwiftUI main app + UIKit keyboard extension),
built unsigned on Codemagic and sideloaded with Sideloadly using a free
Apple ID. No Mac needed at home.

## Features

- Clean Apple-style design, light/dark/auto theme (gear button inside
  the keyboard cycles Auto / Light / Dark), always-visible number row
  `1–0`, big blank space bar (drag on it to move the cursor), no globe
  key (iOS shows its own), character preview always off.
- Small secondary symbols on the A and Z rows, plus U `,` I `"` O `.`
  P `?`; long-press a key to insert its secondary symbol. The `123`
  symbols page has its own delete key.
- **Languages: English, ગુજરાતી (Gujarati), हिन्दी (Hindi)** — tap
  `EN / ગુ / हि` to cycle, long-press to pick from a list. Gujarati /
  Hindi vowels and matras are on the `123` page.
- **Minimum spell check, smoothness first:** no checking at all while
  typing. After space / punctuation / return, the completed word is
  checked on-device (`UITextChecker`, no AI/network): the wrong word
  shows red-underlined in the top bar with the correction beside it —
  tap the correction to replace, tap the wrong word to keep it.
  **Fix all** corrects the whole text (emails/URLs/codes are skipped).
  No next-word predictions. Auto spell change after space and haptic
  touch are **OFF by default**; turn them on in the gear settings
  inside the keyboard.
- **Emoji panel:** full iOS categories, bigger emojis, exact iOS-style
  Search Emoji (type a word, matching emojis come live), long-press
  a person/hand emoji for skin tones
  (7 per row), Frequently Used, category tabs, ABC back button, and
  an Apple-style **search bar** on top (try `india`, `cat`, `smile`,
  `red heart`, `namaste`).
- **Clipboard:** closed behind its button; tap it to see the last 20
  copies (All copies / 📌 Pinned tabs, icon-only copy/pin/delete).
  Capture happens only when the panel is opened — the pasteboard is
  never read in the background, so there is no repeated Allow Paste
  prompt. Needs **Allow Full Access**.

## Build (Codemagic)

1. Push to GitHub repo `harit1910/harit-keyboard` (main branch).
2. Codemagic → **Harit Keyboard unsigned IPA** → Start new build.
3. Download `HaritKeyboard.ipa` from the build artifacts.

## Install (Sideloadly)

1. Connect iPhone to the computer, open Sideloadly, drag in the IPA,
   sign in with Apple ID, Start. Install over the old app to keep data.
2. iPhone: Settings → General → Keyboard → Keyboards → Add New
   Keyboard → **Harit Keyboard**, then tap it and turn **Allow Full
   Access ON** (needed for clipboard history).
3. In any app, long-press the globe key and select Harit Keyboard.

Free Apple ID signing expires after **7 days** (max 3 sideloaded
apps). Re-sign with Sideloadly on the computer before expiry;
settings, clipboard and language choice are kept.

## Notes

- Sideloadly strips the App Group, so main-app settings may not reach
  the keyboard. Use the **gear button inside the keyboard** for auto
  spell change, haptics, key sound and theme — those always work.
- Custom keyboards cannot use the dictation microphone, and iOS
  switches to the system keyboard for password fields (Apple rule).
- A keyboard cannot draw a red underline inside another app; the
  red-underlined wrong word is shown in the keyboard's top bar.

## Project structure

```
project.yml                  XcodeGen project (app + extension)
codemagic.yaml               Codemagic unsigned IPA build
HaritKeyboard/               SwiftUI main app (setup, clipboard, settings)
KeyboardExtension/           UIKit keyboard (UIInputViewController)
Shared/                      Clipboard store, spell checker, settings
```

Bundle IDs: app `com.harit.keyboard`, extension
`com.harit.keyboard.extension`, App Group `group.com.harit.keyboard`.
Minimum iOS 16.
