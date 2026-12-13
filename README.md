# Local Dictation

Hold a shortcut and speak. The live models type at your cursor as you talk. With Apple Speech or Whisper, you review the transcript and choose what to insert. Speech and cleanup run on this Mac.

Source: [github.com/gmperkinsmba/local-dictation](https://github.com/gmperkinsmba/local-dictation).

## First use

1. Build and open `Local Dictation.app` using the steps below.
2. Pick a speech model and a cleanup model. Apple Speech and cleanup Off need no model download.
3. Select **Select, Install, and Use**. Local Dictation downloads only the models you chose.
4. Allow microphone access. Allow Accessibility access for the global shortcut.
5. Hold **Control + Shift + Space** to speak, or choose **Globe / Fn** in Settings. Release the shortcut to finish. For Apple Speech and Whisper, review the result and choose a version to insert.

Speech and cleanup run on this Mac. Apple Speech is used only when macOS reports on-device recognition support. Local Dictation forces on-device recognition and stops if the Mac cannot provide it. It never sends audio to a network speech service.

## Live dictation

Choose Cohere Transcribe 2 or its smaller Nano version. Both use the built-in clean transcript setting and a few English grammar rules. For example, "we was gonna meet" becomes "We were going to meet." Both skip the separate cleanup model.

- Say "Keep the first sentence. Meet on Tuesday. What I really mean is meet on Wednesday." You get "Keep the first sentence. Meet on Wednesday." The command works within a single hold. Say "literal what I really mean is" to type the phrase itself.
- Say "delete the last sentence" to remove the last sentence from this hold. Check where the recognizer put the sentence break after a correction.
- Say "numbered list, number one, call Lee, number two, confirm the date." For bullets, say "bullet points, call Lee, next bullet, confirm the date."
- Choose **Learn a correction** in the LD menu for a recurring mishearing. Enter the words you saw and their replacement. Leave the replacement blank to remove the entry. These spellings apply on the next hold and stay in the local vocabulary file. They do not retrain the speech model.

## Globe shortcuts

- Hold Fn to talk. Release it to finish. Look for the green LD meter near the bottom of the display with your active window. The bars stay in place and change height gradually. If you turn on Reduce Motion in macOS, the bars stay still.
- Double-tap Fn to keep recording. A lock replaces the dot. Tap Fn again to finish, or choose **Finish hands-free dictation** from the LD menu. Live hands-free sessions continue past 90 seconds. Locking the Mac or putting it to sleep stops recording.
- A single quick tap by itself discards the audio. During a recording, you can type without stopping the microphone. Escape cancels the recording and removes the live draft if the field still matches. It leaves your typed text in place.

Set the Mac's Globe key action to Do Nothing if it opens the emoji picker. While Wispr Flow runs, the Globe option temporarily uses Control + Shift + Space. Choose **Use Globe / Fn and quit Wispr Flow** from the LD menu to switch back.

The LD meter stays visible while you speak. There is no floating transcript. In a standard editable field, the words appear at the cursor. If you type at the end of a live draft, the draft continues to update before your notes. If text was already selected or the field lacks inline editing, insertion waits until you finish. Moving the cursor or editing elsewhere stops automatic edits.

If Local Dictation can't insert the text, it copies the full transcript to your clipboard. Press **⌘V** to paste it anywhere. A notice disappears after five seconds. **Escape** dismisses it early and leaves the text on your clipboard. If you saw part of the draft appear in the original field, check for duplicate text before you paste. If the clipboard is unavailable, choose **Recover dictation…** in the LD menu.

In Apple Terminal, focus the prompt or click it just as you start speaking. Local Dictation waits about a second before it types in the original window. A click can choose another window until the first words appear. Once a draft appears, keep that prompt in focus. Switching windows stops updates and prevents a second copy.

In a Codex CLI prompt inside tmux, words appear as you speak. Local Dictation checks the visible text up to the cursor before it corrects a word. You can type notes at the end of the draft. Fn finishes the text and leaves it in the prompt. Escape removes the draft only if the app can verify all of it. For a long draft, some words can scroll out of view.

Live Terminal edits require Homebrew tmux on its default server with `focus-events` on and one focused client. If the prompt does not support live edits, Local Dictation pastes once when you finish. If it loses track of an existing draft, it copies the transcript for recovery. A drag, a click outside the text area, a navigation key, a shortcut or an app switch stops automatic insertion. The microphone stays on. If you select text or use Secure Keyboard Entry, the app skips insertion. Terminal gets one line, even for lists. Local Dictation never presses Return.

## Build and run

Requirements: macOS 14 or newer, Xcode Command Line Tools, and `python3` on your PATH for the signed-app installer. MLX models need an Apple silicon Mac. Apple Speech can run on other Macs if macOS supports on-device recognition for the chosen language. The installed app does not need Python for Apple Speech.

Install the compiler tools once:

```sh
xcode-select --install
```

Build the menu bar app:

```sh
./build.sh
```

The app is written to `dist/Local Dictation.app`. Install the signed, owned bundle, then open it:

```sh
./install.sh
open "$HOME/Applications/Local Dictation.app"
```

The app stays in the menu bar. Choose Quit Local Dictation from its menu to close it.

If you start the app at login, open the installed copy without arguments. A changed ad-hoc signature can make macOS ask for access again after an update. Your model and shortcut stay selected. If macOS still delivers Fn but blocks automatic insertion, live dictation copies the transcript when you finish. Choose **Check permissions…** in the LD menu to restore automatic insertion.

If you have an earlier build, quit Fispr Wlow before opening Local Dictation. The new display name keeps the old bundle identifier and settings, so your choices carry over. Remove the old `~/Applications/Fispr Wlow.app` copy after confirming the new app opens.

Apple Speech works without Python. When you choose an MLX model, the app needs Python 3.12. Install it with Homebrew if needed:

```sh
brew install python@3.12
```

For Whisper and Qwen the app creates a private Python environment in `~/Library/Application Support/Fispr Wlow/runtime` and installs the hash-checked runtime lock for the model tools you selected. The live models use a separate environment under Fispr Wlow/live. The locks target Apple silicon and Python 3.12. It does not use a Hugging Face login or token. Model files go in `~/Library/Application Support/Fispr Wlow/models`.

**Compatibility:** The app keeps bundle identifier `com.gmperkinsmba.fisprwlow` and the existing `~/Library/Application Support/Fispr Wlow` folder. This preserves saved settings, downloaded models, and any transcript history you chose to keep.

## Model choices

Download sizes are measured from pinned model files and exclude Python runtime packages. The first Whisper setup also downloads a roughly 139 MB PyTorch wheel and other pinned dependencies. Memory amounts are rough estimates; actual use depends on macOS and other open apps.

| Model | Use | Download | Memory estimate |
| --- | --- | ---: | ---: |
| Apple Speech | Built into macOS; no model download | none | macOS managed |
| Cohere Transcribe 2 Nano, 8-bit | Live English, smaller model | 568 MB | varies with audio length |
| Cohere Transcribe 2, 8-bit | Live English | 2.57 GB | varies with audio length |
| Whisper Tiny English, 4-bit | Fastest Whisper option | about 51 MB | about 0.5 GB |
| Whisper Base English, 4-bit | More speech detail | about 81 MB | about 0.8 GB |
| Whisper Large v3 Turbo | Largest Whisper option | about 1.6 GB | about 4 GB |
| Cleanup Off | Keep recognized words as-is | none | none |
| Qwen3 0.6B, 4-bit | Light punctuation and filler cleanup | about 335 MB | about 1.2 GB |
| Qwen3 1.7B, 4-bit | Better wording and paragraph breaks | about 968 MB | about 2 GB |

The Whisper models support English. Each card shows its model-file download and memory estimate before the app installs it. You can change the choices later in Settings. Model files are pinned to revisions in `Sources/ModelCatalog.swift` and `LocalModelRunner.py`. Downloads exclude Python files and remote model code. Runtime dependency versions and wheel hashes are pinned in `requirements/`. Before install completes and before each model load, Local Dictation checks every allowed model file against its SHA-256 manifest. Larger models may take longer to start because their files are checked at load time. This detects changed or incomplete files; it does not encrypt files or prove who published them.

## Privacy and limits

- Audio is held in a temporary WAV file while local Whisper runs. The file is deleted after transcription or cancellation. Apple Speech and live speech use memory. One live model stays loaded while selected. The app passes audio to it over a private pipe.
- Transcript history is off by default. Turn it on in Settings to keep the last 100 transcripts (formatted text for live dictation, raw speech for review mode) in this Mac account.
- In review mode, cleanup text is shown next to the recognized text. If cleanup changes a recognized number or capitalized name, only the original is offered.
- In Review, select text and press **⌘C** to copy it. **⌘A**, **⌘V** and **⌘X** select all, paste and cut in the active field.
- Automatic insertion checks that the original field or the Terminal prompt you clicked still has focus. Live Codex edits use a temporary tmux buffer and leave the Mac clipboard alone. The app reads the visible cursor row and up to ten preceding rows for wrapped prompts. It does not save those rows. A final paste restores the previous clipboard if it hasn't changed.
- You can change permissions in System Settings. All models need Microphone. Apple Speech also needs Speech Recognition. Automatic insertion needs Accessibility.
- The app supports English and four shortcut choices. Holds and review mode recordings stop after 90 seconds.
- Local model install needs an internet connection. Audio and transcript inference do not.

## Checks

To check the last insertion, run `defaults read com.gmperkinsmba.fisprwlow setupStatus`. The insertion status shows whether Local Dictation edited the prompt, sent the paste shortcut or stopped. It doesn't include dictated text, clipboard data or window titles.

Run the local core checks:

```sh
./test.sh
```

The checks include live cursor edits, sentence corrections, lists, vocabulary and model pinning. They use synthetic text and audio only. They do not open the microphone. They cover the model catalog, shortcut matching, session invalidation, focused-field checks, cleanup fact checks, inference output parsing, and safe model download policy.

After installing the full Cohere model and the Samantha system voice, run ./test-live.sh for a speech test. It plays generated speech through the worker in real time and checks that a numbered list lands between two pieces of text in a Mac text view. This test leaves the microphone and global shortcuts alone.

**Remove the app and its local data**

Quit Local Dictation from its menu, then run:

```sh
rm -r "$HOME/Applications/Local Dictation.app"
rm -r "$HOME/Library/Application Support/Fispr Wlow"
```

The second command removes downloaded models and any transcript history you chose to keep.

## Licenses

Original source code is MIT licensed. See `THIRD_PARTY_NOTICES.md` for runtime and model terms, including the Whisper conversion license note.
