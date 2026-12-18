# Context

Local Dictation turns speech into live or reviewed text in the original field or an Apple Terminal window the user clicks during live recording.

First principle: turn speech into clean text locally while users control models, edits, and insertion.

## Records and state

- Speech model choice is the local recognizer selected by the user.
- Cleanup model choice is a local text model selected by the user, or Off.
- Dictation preferences are local app settings. Transcript history is off until enabled.
- On first launch, the Apple silicon setup window offers Cohere Transcribe 2 · Live (`cohere-full`), Globe / Fn and cleanup Off. Intel Macs start with Apple Speech and Control + Shift + Space. Download the selection only after confirmation. Keep saved choices on updates.
- The full live model uses the 8-bit MLX Community conversion of Cohere Transcribe 2. The worker requests clean English transcripts. The speech model handles cleanup in live mode.
- A capture is one microphone session. Holds and review mode stop at 90 seconds. A live double-tap session stays on until the next Fn tap, an explicit stop or cancellation, lock or sleep. The meter reads the microphone signal only while capturing. Apple Speech uses the live stream in memory. Cohere uses a persistent local worker with one partial in flight. It releases the session audio and interim text on finalization or cancellation. Whisper uses a temporary WAV that is deleted after inference or cancellation.
- Model files live in the user's Application Support folder, outside this repository.
- The LD meter samples the peak microphone level five times per second. The bars stay in place and change height by at most one point per sample. The meter stays still with Reduce Motion enabled.
- Earlier builds used the display name Fispr Wlow. The display name is now Local Dictation. Keep bundle identifier `com.gmperkinsmba.fisprwlow` and the `~/Library/Application Support/Fispr Wlow` data folder unchanged so existing settings, models, and opt-in history remain available.

## Invariants

- Speech recognition uses Apple Speech only when macOS reports on-device support, with network recognition disabled, or it uses the selected local MLX Whisper or Cohere model.
- There is no cloud fallback. A missing model or denied microphone access stops the session. Apple Speech also requires Speech Recognition. If macOS delivers a live shortcut without Accessibility, copy the transcript at the end. Require Accessibility for automatic insertion. Never open model settings in response to a dictation shortcut.
- Cleanup cannot execute system commands. Live dictation applies English formatting rules and a local spelling dictionary. Spoken revisions address only text dictated during the current hold. Review mode waits for the user to choose a version.
- If the separate cleanup model changes a recognized number or capitalized name token, the app shows the speech result unchanged.
- Insertion starts in the original nonsecure editable field. Each live update verifies the expected value and selection from the previous edit. It replaces only the changed suffix of the current draft. An existing selection waits for release. A mismatch stops insertion. It uses direct accessibility text insertion when supported, or a paste fallback that restores all clipboard types unless the user changes the clipboard. It never sends Return.
- Typing during capture leaves the microphone on. A live draft accepts a typed insertion at the last verified caret if the surrounding text still matches. Further revisions preserve the typed text and restore the caret after it.
- If live insertion fails, copy the full transcript as plain text, including line breaks. If the worker fails after a partial result, copy the partial and label it as such. A five-second notice keeps the current app focused. Escape dismisses the notice. Neither timeout nor dismissal restores the previous clipboard. If the clipboard rejects the copy, keep the text in memory for Recover dictation in the LD menu.
- Review sends Command-A, C, V and X to the focused text view. An explicit copy stays on the clipboard.
- During live recording, a single left click can select an Apple Terminal prompt if no other field contains a live draft. Allow up to four points of pointer movement. Check that the press and release hit the same text area. If Terminal is still activating, check that area again when recording stops. If macOS consumes mouse-up, require a released button and check the original point again. An app switch alone never picks a destination.
- The setup status reports the insertion outcome. It contains no transcript, clipboard contents or window title.
- Show the meter during live speech. Reserve the floating panel for errors and clipboard recovery. Never show partial transcripts in that panel.
- In Apple Terminal, verify the process, window, text area, empty selection and Secure Keyboard Entry before each edit. A drag, a click elsewhere, a navigation key, a shortcut or an app switch blocks insertion. Terminal receives one line with control characters removed.
- A live Codex draft requires one focused tmux client under the Terminal process. Bind the draft to its server, client, session, window and pane. Check the visible prompt and verify all text that an edit will cross or remove. Ignore unrelated output. Use a temporary tmux buffer for speech and delete it after paste. Never send speech as command arguments. Preserve typed text after the draft. On cancellation, remove only a verified draft.
- If live Terminal edits are unavailable before the first edit, use a single paste at the end. After live edits begin, never paste the full transcript again. If the app cannot verify the draft, leave it alone and offer clipboard recovery.
- Installed model repositories are revision-pinned and download only weight and data files. Model code is not loaded. The Hub client's tree listing for the selected revision is local download metadata. It never supplies a model file or an expected hash.

## Local signing

The optional per-app certificate fingerprint selects the same Keychain identity on each Mac build. The bundle identifier stays fixed. Signing failures stop the build.
