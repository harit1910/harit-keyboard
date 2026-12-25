# Harit Keyboard — iOS custom keyboard

Native iOS keyboard app (SwiftUI main app + UIKit keyboard extension),
built unsigned on GitHub Actions and sideloaded with SideStore/Sideloadly
using a free Apple ID. No Mac needed at home.

## Features

- Clean design, light/dark/auto theme, always-visible number row `1–0`
- QWERTY with small secondary symbols (long-press a key for its symbol)
- **Languages: English, ગુજરાતી (Gujarati), हिन्दी (Hindi)**
  - Tap the `EN / ગુ / हि` key to cycle language; long-press it to pick from a list
  - Selected language is remembered
  - Enable/disable Gujarati/Hindi in the app → Settings → Languages
  - Globe key still switches to other iPhone keyboards (`advanceToNextInputMode`)
  - Gujarati/Hindi layouts include vowels and matras on the `123` symbols page
- Spell-check bar above the keyboard: **corrections for the current word only,
  no next-word predictions**. Centre suggestion = best correction (tap it, or
  press space to auto-correct). ✓ when the word is already correct.
  Previous-word checking and a **Fix all** button. On-device `UITextChecker`,
  no AI/network. Spell check is full for English; for Gujarati/Hindi it is
  used only if iOS supports checking that language, otherwise the bar stays empty.
- Emoji panel with categories + recents
- Clipboard: panel stays closed; tap the clipboard button (top-right of the
  suggestion bar) to see your **last 20 copies**, tap to paste, pin or delete.
  Needs **Allow Full Access** (see below).
- Shift + CAPS (double-tap), backspace hold-to-delete, key popup, haptics

## 1. Upload to GitHub

1. github.com → sign in → **New repository** → name `harit-keyboard` → Private → Create.
2. **Uploading an existing file** → drag ALL files and folders from this
   project → Commit changes.
   - ⚠️ The `.github` folder is hidden and drag-and-drop sometimes skips it.
     Check the repo has `.github/workflows/build.yml`. If missing:
     Add file → Create new file → name it `.github/workflows/build.yml` →
     paste the content from this project → Commit.
3. The workflow also runs automatically on push to `main`.

## 2. Build the IPA on GitHub

1. Repo → **Actions** tab → **Build iOS IPA** → **Run workflow**.
2. Wait for the green tick (first run takes a few minutes).
3. Open the finished run → download artifact **HaritKeyboard-ipa** →
   unzip it → `HaritKeyboard.ipa`.

The IPA is unsigned on purpose; SideStore/Sideloadly signs it with your
Apple ID during install.

## 3. Install SideStore on iPhone (one time, needs a computer)

1. On Windows/Mac install **iloader** (SideStore's installer) and
   iTunes / Apple Devices drivers.
2. Connect iPhone by cable → **Trust** → enter passcode.
3. On iPhone install **LocalDevVPN** from the App Store (free) —
   SideStore needs it to refresh apps on the phone.
4. Open iloader → sign in with your Apple ID → install SideStore.
5. iPhone: Settings → Privacy & Security → **Developer Mode ON** →
   restart → Turn On.
6. Settings → General → VPN & Device Management → your Apple ID → **Trust**.
7. Open LocalDevVPN → Connect. Open SideStore → sign in with the same
   Apple ID → My Apps → **Refresh** SideStore once.

> Prefer Sideloadly? Install Sideloadly on the computer, drag the `.ipa`
> in, sign in, Start. But re-signing then needs the computer every 7 days —
> SideStore refreshes from the phone, which is why it is recommended here.

## 4. Install Harit Keyboard

1. Send `HaritKeyboard.ipa` to the iPhone (AirDrop / Files / WhatsApp to
   yourself → Save to Files).
2. LocalDevVPN → Connect. SideStore → **+** → select the `.ipa` → install.
3. Settings → General → Keyboard → Keyboards → **Add New Keyboard** →
   **Harit Keyboard**.
4. Tap Harit Keyboard → **Allow Full Access ON**
   (required for clipboard history; without it the clipboard panel stays empty).
5. Open WhatsApp → long-press the globe 🌐 → Harit Keyboard.
   Test: number row, `EN/ગુ/हि` language key, spell-check bar, clipboard button.

## 5. Refresh every 7 days — from the phone, no computer

Free Apple ID signatures expire after **7 days**. Before that:

1. Open **LocalDevVPN** → Connect.
2. Open **SideStore** → My Apps → **Refresh All**.
3. SideStore and Harit Keyboard both get a fresh 7 days.
   Clipboard, settings and language choice stay safe.

Set a weekly reminder. If SideStore itself expires, redo step 3 with a computer.
If the keyboard stops opening after 7 days, just refresh — data is not lost.

Free Apple ID limits: max **3 sideloaded apps** at once (SideStore counts as
one, Harit Keyboard as one), 7-day expiry. A paid Apple Developer account
($99/year) extends signing to 1 year.

## 6. Updating

Change code → push to GitHub → Actions builds a new `.ipa` → install it over
the old one in SideStore. Settings/clipboard are kept.

## Project structure

```
project.yml                  XcodeGen project definition (app + extension)
HaritKeyboard/               SwiftUI main app (setup, clipboard, settings)
KeyboardExtension/           UIKit keyboard (UIInputViewController)
Shared/                      Clipboard store, spell checker, language settings
.github/workflows/build.yml  GitHub Actions unsigned IPA build
```

Bundle IDs: app `com.harit.keyboard`, extension `com.harit.keyboard.extension`,
App Group `group.com.harit.keyboard`. Minimum iOS 16.

## Notes / known risks

- App Groups on a free Apple ID: SideStore/AltStore-style signing may
  rewrite bundle/App Group IDs (appending the team ID) or strip the App
  Group, which is how the app and keyboard share clipboard and settings.
  The code probes for the rewritten group ID automatically. If sharing is
  still unavailable on your install, app Settings cannot reach the
  keyboard — use the **gear button at the top-right of the keyboard**
  instead: auto spell change, haptic touch and key sound toggles there
  apply immediately and are remembered by the keyboard itself.
  **Sideloadly:** Sideloadly strips the App Group, so main-app settings
  cannot reach the keyboard. Haptic touch and auto spell change after
  space are therefore **OFF by default** in the keyboard; turn them ON
  only from the gear settings inside the keyboard if wanted. Suggestion
  tap correction and Fix all still work while auto change is OFF.
- Custom keyboards cannot use the dictation microphone, and iOS switches to
  the system keyboard for password fields. This is an Apple rule for all
  third-party keyboards.
- Clipboard capture happens while the keyboard is open (it checks the
  pasteboard when it appears and once a second while visible), because iOS
  does not let a keyboard watch copies in the background.
