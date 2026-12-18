# Local Dictation

Hold Fn and speak. The words appear at your cursor as you talk. Release Fn to finish, or double-tap for hands-free dictation. The small LD meter shows when the mic is on. There is no floating transcript.

Local Dictation is a Mac menu bar app. The live setup uses [Cohere Transcribe 2, full 8-bit MLX version](https://huggingface.co/mlx-community/cohere-transcribe-2.0-8bit). Speech recognition runs on your Mac. After setup you can dictate offline. You don't need a subscription, a Hugging Face account or an API key.

## Install on Apple silicon

You'll need macOS 14 or later, Xcode Command Line Tools and [Homebrew](https://brew.sh/). If you need the compiler tools, run `xcode-select --install` and let the installer finish first. Then run these commands in Terminal.

```sh
brew install python@3.12
git clone https://github.com/gmperkinsmba/local-dictation.git
cd local-dictation
./build.sh
./install.sh
open "$HOME/Applications/Local Dictation.app"
```

On a new Apple silicon installation, the setup window starts with these choices. If you've used the app before, it keeps your saved settings.

| Setting | Live setup |
| --- | --- |
| Speech model | Cohere Transcribe 2 · Live (full version) |
| Cleanup model | Off |
| Hold-to-talk shortcut | Globe / Fn |
| Keep a local transcript history | Off |
| Language and transcript mode | English, clean |

1. Click **Select, Install, and Use**. The app downloads the model and installs its private Python environment. Wait for the model to load.
2. Click **Microphone and shortcut permissions…**. Allow Microphone for recording and Accessibility for automatic insertion. You can check both under System Settings > Privacy & Security.
3. Click in a blank TextEdit document. Hold Fn and say "Meet on Wednesday." Release Fn. You should see one copy of the sentence in the document.

For a live Codex prompt, see [Apple Terminal and tmux](#apple-terminal-and-tmux). For Intel Macs and other speech models, see [Model choices](#model-choices).

## Which model to use

Choose **Cohere Transcribe 2 · Live** in the LD menu under Settings. The app calls this model `cohere-full`. It uses the [MLX Community 8-bit conversion](https://huggingface.co/mlx-community/cohere-transcribe-2.0-8bit) of [Cohere Labs' original model](https://huggingface.co/CohereLabs/cohere-transcribe-2.0). Both model cards list Apache 2.0. The smaller Nano option is a separate download.

- The app downloads [revision `062c60e1cbad7fdb2591235b569fb8ba6b709f8b`](https://huggingface.co/mlx-community/cohere-transcribe-2.0-8bit/tree/062c60e1cbad7fdb2591235b569fb8ba6b709f8b). The model files total about 2.57 GB. The Python packages take additional space.
- The files live in `~/Library/Application Support/Fispr Wlow/models/mlx-community/cohere-transcribe-2.0-8bit/`. The older folder name keeps existing installations working.
- The app checks file sizes and SHA-256 hashes against the [model manifest](model-integrity-manifest.json) after download and before loading. You don't need to copy weights or install MLX packages by hand.
- [LiveSpeech.py](LiveSpeech.py) runs [MLX Audio](https://github.com/Blaizzy/mlx-audio) with `language="en"` and `transcript_mode="clean"`. The [live runtime lock](requirements/macos-arm64-py312-live.lock) pins MLX Audio 0.6.10 and MLX 0.32.5. The live models skip the separate cleanup model.

## Live dictation

Both live models use a few English grammar rules. For example, "we was gonna meet" becomes "We were going to meet."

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

## Apple Terminal and tmux

For words to appear as you speak in [Codex CLI](https://github.com/openai/codex), run Codex inside [tmux](https://github.com/tmux/tmux) in Apple Terminal. You can skip this setup for regular text fields. If you already have Codex, you can start a new session with these commands.

```sh
brew install tmux
tmux new-session -s dictation
```

Inside that session, run the following commands. For future sessions, put `set-option -s focus-events on` in `~/.tmux.conf`.

```sh
tmux set-option -s focus-events on
codex
```

Focus the prompt or click it just as you start speaking. Local Dictation waits about a second before it types in the original window. A click can choose another window until the first words appear. Once a draft appears, keep that prompt in focus. Switching windows stops updates and prevents a second copy.

In a Codex CLI prompt inside tmux, words appear as you speak. Local Dictation checks the visible text up to the cursor before it corrects a word. You can type notes at the end of the draft. Fn finishes the text and leaves it in the prompt. Escape removes the draft only if the app can verify all of it. For a long draft, some words can scroll out of view.

Live Terminal edits require Homebrew tmux on its default server with `focus-events` on and one focused client. If the prompt does not support live edits, Local Dictation pastes once when you finish. If it loses track of an existing draft, it copies the transcript for recovery. A drag, a click outside the text area, a navigation key, a shortcut or an app switch stops automatic insertion. The microphone stays on. If you select text or use Secure Keyboard Entry, the app skips insertion. Terminal gets one line, even for lists. Local Dictation never presses Return.

## Updates and compatibility

To update a build from source, quit Local Dictation from the LD menu. From the existing checkout, run these commands.

```sh
git pull --ff-only
./build.sh --replace-build
./install.sh
open "$HOME/Applications/Local Dictation.app"
```

The installer needs `python3` on your PATH. It checks the signature on `dist/Local Dictation.app`, installs it under `~/Applications` and saves the previous app as a backup. See [Security](SECURITY.md) for signing details.

If you start the app at login, open the installed copy without arguments. A changed ad-hoc signature can make macOS ask for access again after an update. Your model and shortcut stay selected. If macOS still delivers Fn but blocks automatic insertion, live dictation copies the transcript when you finish. Choose **Check permissions…** in the LD menu to restore automatic insertion.

If you have an earlier build, quit Fispr Wlow before opening Local Dictation. The new display name keeps the old bundle identifier and settings, so your choices carry over. Remove the old `~/Applications/Fispr Wlow.app` copy after confirming the new app opens.

The app keeps bundle identifier `com.gmperkinsmba.fisprwlow` and the existing `~/Library/Application Support/Fispr Wlow` folder. This preserves settings, models and any transcript history you chose to keep. The app installs live speech packages in `live/.venv` and Whisper or Qwen packages in `runtime/.venv` under that folder.

## Model choices

MLX models require Apple silicon and Python 3.12. On an Intel Mac, follow the [install steps](#install-on-apple-silicon) with `python3` available for the installer. Skip the Homebrew step. Choose Apple Speech and cleanup Off. The initial Intel shortcut is Control + Shift + Space. Apple Speech needs Speech Recognition permission and on-device English support. The app stops if macOS cannot provide on-device recognition. It never sends audio to a network speech service.

With Apple Speech or Whisper, you review the transcript and choose what to insert. Choose **Change shortcut…** in Settings to change the hold-to-talk key.

Download sizes are measured from pinned model files and exclude Python runtime packages. The first Whisper setup also downloads a roughly 139 MB PyTorch wheel and other pinned dependencies. Memory amounts are rough estimates; actual use depends on macOS and other open apps.

| Model | Use | Download | Memory estimate |
| --- | --- | ---: | ---: |
| Apple Speech | Built into macOS; no model download | none | macOS managed |
| [Cohere Transcribe 2, 8-bit](https://huggingface.co/mlx-community/cohere-transcribe-2.0-8bit) | Live English, full model | 2.57 GB | varies with audio length |
| [Cohere Transcribe 2 Nano, 8-bit](https://huggingface.co/mlx-community/cohere-transcribe-2.0-nano-8bit) | Live English, smaller model | 568 MB | varies with audio length |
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

To check the last insertion, run the following command.

```sh
defaults read com.gmperkinsmba.fisprwlow setupStatus
```

For the full live setup, look for `model = "cohere-full"`, `shortcut = "Globe / Fn"` and a value of `1` for `loaded`, `microphone` and `accessibility`. After a live Codex edit, look for `insertion = "inserted in Terminal"`. If you see `draft changed`, check the prompt before pasting the recovery copy. The status contains no dictated text, clipboard data or window titles.

Run the local core checks:

```sh
./test.sh
```

The checks include live cursor edits, sentence corrections, lists, vocabulary and model pinning. They use synthetic text and audio only. They do not open the microphone. They cover the model catalog, shortcut matching, session invalidation, focused-field checks, cleanup fact checks, inference output parsing, and safe model download policy.

After installing the full Cohere model and the Samantha system voice, run `./test-live.sh` for a speech test. It plays generated speech through the worker in real time and checks that a numbered list lands between two pieces of text in a Mac text view. This test leaves the microphone and global shortcuts alone.

**Remove the app and its local data**

Quit Local Dictation from its menu, then run:

```sh
rm -r "$HOME/Applications/Local Dictation.app"
rm -r "$HOME/Library/Application Support/Fispr Wlow"
```

The second command removes downloaded models and any transcript history you chose to keep.

## Licenses

Original source code uses the [MIT license](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for runtime and model terms, including the Whisper conversion license note.

## Keep macOS permissions across local builds

To reuse a signing identity, save its 40-character certificate SHA-1 fingerprint in `~/.config/macos-app-signing/com.gmperkinsmba.fisprwlow`. Use a code-signing identity in your Mac keychain. Keep the private key in Keychain. Run the usual build command. The first change of identity can require new privacy approvals. If the configured signature fails verification, the build stops.
