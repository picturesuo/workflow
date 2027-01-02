# State machines in WorkFlow

An implicit state machine is state spread across flags, optionals or copies, with its transitions scattered across callbacks, timers and Tasks. This page writes down each one the app runs: its states, its transitions, and what must always hold. Why each came to be this way is in git history; the target shape is in [architecture.md](architecture.md).

| Machine | Code | Shape |
|---|---|---|
| Recorder | `AudioRecorder` | one lock and one serial queue per the table below |
| Shortcut press | `ShortcutManager` | four fields |
| Dictation session | `IndicatorViewModel`, `ContentViewModel`, `DictationFinish` | flags and timers, in two places |
| Recovery after a crash | `RecordingRecovery` | pure cores, `RecordingRecoveryCore` and `WAVLayoutCore` |
| Queue and speech engine | `TranscriptionQueue`, `TranscriptionService` | flags plus each row's database status |
| Another app's microphone button | `MicrophoneRequests` | pure core; the table is in `MicrophoneRequestCore`'s doc comment |

## Recorder

Ownership is one `RecordingLane` per purpose, dictation and meeting, so both can record at once in either order. Start and cancel take and give up ownership at once on the caller's thread; a stop gives it up on the queue, after any open still under way. Captures, timers and the shared system input live on that serial queue. The first open capture sets the system input and the last to close restores it.

| Owner phase | Event | Next | Effects |
|---|---|---|---|
| idle | reserve(A) | A opening | open(A) |
| any, owned by X | reserve(A) | unchanged | refuse(A) |
| A opening | opened(A, needs connection) | A connecting | publish, monitorConnection |
| A opening | opened(A) | A live | publish |
| A opening | openFailed(A) | idle | publish, reportStartFailure(A) |
| A opening | stop(A) | unchanged | the stop waits behind the open, then runs from the phase the open left |
| A opening | cancel(A) | idle | an open not yet begun never happens; one under way is closed and its audio deleted |
| A connecting | connected(A) | A live | publish |
| A connecting, live | captureEnded(A) | A ended | publish, notifyCaptureEnded(A); audio kept |
| A connecting, live, ended | stop(A) | idle, A detached(finishing) | publish, finishAfterTail(A) |
| A connecting, live, ended | cancel(A) | idle | publish, closeAndDiscard(A) |
| A detached(finishing) | tailFinished(A) | removed | the capture closes; resolveStop(A, audio), or no audio and the file deleted when it is shorter than `minimumRecordingDuration` (0.35 s) |
| not owner | stop(B) | unchanged | resolveStop(B, no audio) |
| not owner | cancel(B), connected(B), captureEnded(B) | unchanged | |

A capture ends on its own, keeping its audio, when:

- the device fails or disconnects: both lanes end. Voice processing that cannot restart ends only its dictation.
- less than 100 MB is free (`AudioRecorder.minimumFreeDiskSpace`) or a write is refused: both lanes end. A start is refused below the same limit.
- no speech is heard for 2 minutes in a dictation or 60 minutes in a meeting (`LongSilenceCore`). Audio the watch cannot read counts as speech.
- the Mac is about to sleep, the screen locks or another user takes over: only the dictation ends.

Invariants:

- A lane is idle exactly when nobody owns it, and a stale id never changes another session.
- Only a cancel, a failed open or a stop shorter than 0.35 s deletes a session's audio. A file whose samples are on disk behind an unfinished header stays for recovery.
- Every stop is answered exactly once, and every opened capture is closed exactly once.
- A capture that ends on its own tells its owner once.

`RecorderLifecycleTests` and `MeetingLifecycleTests` drive the real recorder through scripted `RecordingHardware`, including a seeded random sequence. What `AVAudioRecorder` leaves on disk when a real device disappears was not observed.

## Shortcut press

`ShortcutManager` keeps only the gesture: `holdMode`, `holdWorkItem`, `pressConsumed` and `pressStartedRecording`. At each press it asks the capsule's dictation whether it is capturing (`IndicatorViewModel.isCapturing`) and keeps no copy of its own.

| Event | Condition | Effects |
|---|---|---|
| keyDown | capturing | stop the dictation |
| keyDown | not capturing | start a dictation and the 0.3 s hold timer |
| hold timer | press still down | hold armed |
| keyUp | hold armed | stop the dictation, if it is still capturing |
| chord (another key or a click in the first second) | this press started a dictation | cancel it, or take back the notice it showed |

Every keyDown, keyUp and chord first cancels the hold timer. After the first second `ModifierKeyMonitor` drops other keys and clicks, so only the release or Esc ends the hold.

macOS fires a hot key only with exactly its own modifiers held, so Esc is registered alone and with the modifiers of each key that can start a dictation (`RecordingTriggerConfiguration.heldEscapes`). For a modifier key that waits until the first second has passed.

## Dictation session

`IndicatorViewModel` (the capsule) holds `state`, `isConfirmingCancel`, `isFinalizing`, `recorderSessionID`, `dictationGeneration`, `isDeliveryCancelled`, `isCaptureCutShort`, `isDiskFull` and two timers. `ContentViewModel` holds its own `state` and `recorderSessionID` for the main window's record button. Both finish through `DictationFinish`, which transcribes, cleans up, saves and, for the capsule, pastes. `LatestDictationGate` decides which dictation may paste.

| Phase | Event | Next | Effects |
|---|---|---|---|
| idle | start in a password field | notice(passwordField) | scheduleDismiss |
| idle | start, an earlier dictation still being recognized or delivered | notice(busy) | scheduleDismiss |
| idle | start, no microphone | notice(noMicrophone) | scheduleDismiss |
| idle | start accepted by the recorder | capturing | retire older deliveries |
| capturing | start failed | notice(recordingFailed or diskFull) | scheduleDismiss |
| capturing, past 10 s | first cancel | capturing(confirming) | the confirmation lasts 5 s |
| capturing | cancel, confirmed or not needed | finished | cancelRecorder, hide |
| capturing | stop, or the capture ended on its own | processing(stopping) | stopRecorder |
| processing(stopping) | no audio | finished, or notice(cutShort) | hide |
| processing(stopping) | audio | processing(transcribing) | transcribe |
| processing(transcribing) | text | processing(refining) | refine |
| processing(transcribing) | text, already cancelled | finished | save only; nothing goes to the cleanup provider |
| processing(transcribing) | empty | finished | discard, hide |
| processing(transcribing) | failed | notice(transcriptionFailed) if still newest | keepAudio |
| processing(refining) | text, newest and not cancelled | delivering | deliver, save |
| processing(refining) | text, stale or cancelled | finished | save only |
| processing(any) | cancel | processing(same, delivery cancelled) | hide |
| delivering | paste failed | notice(pasteFailed or clipboardFailed) | scheduleDismiss |
| delivering | History refused the row | notice(notSaved) if still newest | text on the clipboard, audio put back, scheduleDismiss |
| notice | dismiss timeout | finished | hide |

A press while an earlier dictation is still in speech recognition is refused with "Processing…". In the short tail after a stop or during cleanup it starts a recording, and the older dictation goes to History only. "The newest dictation is the one pasted" is deliberate and tested (`LatestDictationDeliveryTests`). Recommendation, not done: deliver every stopped dictation in stop order, and never refuse a recording.

Known gaps:

- The window's record button does not know about a shortcut dictation. It looks ready while one records, and pressing it shows an error.
- `isConfirmingCancel` outside a recording, and `isFinalizing` outside transcription, can be represented; nothing prevents them.

## Recovery after a crash

A dictation reaches History only after transcription, cleanup and paste, so a crash before then leaves just the recorder's `<UUID>.wav` in `temp_recordings`, beside History. At launch, and daily while WorkFlow stays open, `RecordingRecovery.recoverThenSweep` turns such files into failed rows with **Regenerate**, then deletes unreferenced ones over 24 hours old. Nothing is transcribed or pasted until the person chooses Regenerate. A lost meeting looks like a dictation, so it comes back as one.

| Fact about a file | Adopted when |
|---|---|
| name | it is `<UUID>.wav` |
| History or queue reference | there is none |
| last modified | before this process launched, and after the stored `recordingRecoveryActiveSince` date |
| audio | at least 0.35 s is on disk |

The first launch of a build that recovers stores its own date and adopts nothing, so audio that an older build left behind after a delete never comes back.

A capture killed while recording has every sample on disk behind a header that declares none. `WAVLayoutCore.layout` finds the samples, and `RecordingRecovery.repairHeader` writes the two size fields in place, reads the file back, and restores its date. If that fails, the original bytes go back. A 32-bit header counts at most 4 GB, so a longer interrupted recording is recovered up to there and its row says the end is missing.

Invariants:

- Recovery never deletes a file, and changes only the two size fields of a file it adopts.
- It adopts nothing, and the sweep deletes nothing, while another WorkFlow runs or when History cannot say what it references.
- The sweep never deletes a file History uses, one written since this WorkFlow opened, or one recovery could not save.
- A row History refuses leaves the audio where it was for the next launch.

Recovery turns every leftover file into a row, so each path that drops a recording must delete its file:

| Outcome | Where the audio goes |
|---|---|
| Pasted, copied or saved; Esc after the stop; superseded by a newer dictation | its History row |
| Recognizer failed | a failed row (`RecordingStore.addFailedDictation`) |
| Esc while recording; too short; no speech; cleanup returned nothing; recognition cancelled; capture failed to start | deleted |
| Meeting stopped | a pending row; deleted if cancelled or too short |
| Row deleted | deleted with the row, also from the recorder's folder |
| History refused the row; header unfinished on a full disk | left for the next launch |

Not recovered, by decision: a dictation whose process dies in the milliseconds between moving its audio into History's folder and saving its row, and an import that dies while its file is being copied. Each leaves a file in History's folder that is never removed.

## Queue and speech engine

`TranscriptionQueue` handles saved audio: meetings, imports and regenerations. Its state is `isProcessing`, `currentRecordingId`, `cancelledRecordingIds` and each row's database `status`. A regeneration is marked by the request in the row's `regeneration` column; its text, filter and rules change only when the new text is written.

`TranscriptionService` reserves the engine per `TranscriptionLane`. `live` is speech a person is waiting for and `queue` is saved audio. Requests in one lane run one at a time, and the two lanes run side by side, so queue work never refuses a dictation (`DictationBesideQueueTests`).

When History refuses a write, no recorded audio is deleted, finished text goes on the clipboard, and the person is told (`UnsavedHistoryTests`):

| What was refused | Audio | Said where |
|---|---|---|
| a finished dictation | back where it was recorded, for the next launch | the main window, and the capsule for a shortcut dictation |
| a stopped meeting | stays where it was recorded, for the next launch | the meeting's alert and menu bar title |
| a meeting ended by quitting | stays for the next launch; its name is lost | the recovered row |
| a waiting row's result | with the row, which waits for the next launch | the main window |
| an imported file | WorkFlow's copy is removed; the original is untouched | the main window |

A row another process finished keeps its audio and transcript: progress or a failure is never written over a finished row (`SharedHistoryTests`).
