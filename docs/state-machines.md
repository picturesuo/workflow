# Implicit state machines in WorkFlow

An implicit state machine is state spread across flags, optionals or duplicate copies, with transitions scattered across callbacks, notifications, timers and Tasks. This page writes each one down explicitly: states, events, transition table, invariants, and the illegal combinations the current code allows. They are ranked by user harm times evidence. A finding counts as **proven** only with a failing test or a trace; everything else is **suspected** and is not fixed blindly.

Sources, in order: the running app under the benchmark in `Scripts/perf/` (numbers in [perf/baseline.md](perf/baseline.md)), failure history (crash reports, fix commits and per-file churn), then the code read with those leads. Churn in the pre-release history, most-fixed first: `ContentView.swift` 78, `Settings.swift` 58, `IndicatorWindow.swift` 50, `OpenSuperWhisperApp.swift` 40, `AudioRecorder.swift` 38, `AppPreferences.swift` 34, `TranscriptionService.swift` 29, `Recording.swift` 29, `ShortcutManager.swift` 25, `TranscriptionQueue.swift` 24.

Target shape and migration order: [architecture.md](architecture.md). Cores live in `DictationCore/`.

## Ranking

Order of work: what a user feels comes first (latency they wait through, hangs and hitches, screens that look or behave off; see [perf/baseline.md](perf/baseline.md)). A machine below is migrated when that removes a measured delay or fixes a proven bug.

| # | Machine | Finding | Harm | Evidence | Status |
|---|---|---|---|---|---|
| 1 | Process exit | Quitting while whisper.cpp runs on a background thread aborts in a static destructor | Crash report on quit; test host aborts after a green run | 8 crash reports on 2026-11-09, one signature | gone: WorkFlow no longer contains whisper.cpp |
| 2 | Recorder | A standard capture that fails on its own deletes the audio, frees the microphone, and tells nobody; the capsule keeps "listening"; a meeting keeps "recording" | Lost dictation or lost meeting with a lying UI | failing tests | fixed: both capture paths keep the audio and tell the owner once, and a meeting saves what it has (see below) |
| 3 | Recorder | Cancel waits on the recorder queue from the main thread, behind microphone start | Main-thread stall on every cancelled press (Esc, modifier used as a shortcut) | failing test on scripted hardware (`RecorderLifecycleTests.testCancelNeverWaitsForAMicrophoneThatIsStillOpening`: 0.55 s on the main thread behind a 0.6 s microphone start) | fixed: cancel ends ownership at once and closes the capture on the recorder queue. The `cancel_after_start` benchmark on a real microphone is still not measured (see perf/baseline.md) |
| 4 | Trigger | The shortcut keeps its own copy of "a dictation is active"; while the capsule shows a notice the next press is swallowed | A press that does nothing | failing tests (`ShortcutPressTests`) | fixed: every press asks the capsule's dictation whether it is recording |
| 5 | Dictation session | The main window keeps a second copy of the dictation state and shows "Ready to dictate" while a hotkey dictation records; clicking record raises an error alert | Confusing, no data loss | failing test | proven (test) |
| 6 | Dictation session | A press shortly after a stop is treated three ways depending on timing (see below) | Either the new speech is not recorded, or the older text is never pasted | characterized by test | product decision, not changed |
| 7 | Transcription queue, engine reservation | Flags plus database status as state; a stored request marks a regeneration | none observed | none | suspected |
| 8 | Dictation session | A live dictation gets its first History row only after transcription, cleanup and paste. If the process died before that (quit, crash, force quit), only the temporary audio file existed; launch recovery read rows only, and the launch sweep deleted the file once it was 24 hours old. A meeting that died before it was stopped was lost the same way. | Silently lost dictation or meeting | failing test (`RecordingRecoveryTests.testAnOrphanedRecordingBecomesOneFailedRowWithItsAudioAndDate`) | fixed: launch adopts the orphaned audio, including a capture killed mid-recording, as a failed row with Regenerate (see below) |

## 1. Process exit

Gone with its cause. whisper.cpp's C++ static destructors ran on the main thread during `exit` while its code still ran on another thread, or while its Metal backend still held a loaded model, and the process aborted. A gate (`ProcessExitGate`, PR #14) made quitting wait for native calls in flight, but not for a loaded model. WorkFlow no longer contains whisper.cpp, so there is no such destructor and no gate: the speech detector runs in Swift and Parakeet in Core ML.

## 2 and 3. Recorder

**Today.** Ownership is one `RecordingLane` per purpose, dictation and meeting, each with its own `AudioRecordingSessionGate` (a lock), so a dictation and a meeting record at the same time in either order. The table below describes one lane. Start and cancel take and give up ownership at once on the caller's thread; a stop gives it up on the queue, so it runs after an open that is still queued or under way. Each lane's capture, its URL and its connection timer, the level and disk timers and the shared system-input switch live on a serial queue: the first open capture sets the system input, later ones read it as is, and the last to close restores it. A standard capture that ends on its own ends both lanes, each keeping its audio; voice processing that cannot restart ends only its dictation. A dictation also ends the same way, keeping its audio while its capture records until the owner's stop, when the Mac is about to sleep (`NSWorkspace.willSleepNotification`), when the screen locks (`com.apple.screenIsLocked`, a distributed notification Apple does not document), when another user takes over (`NSWorkspace.sessionDidResignActiveNotification`), and after `LongSilenceWatch.standardLimit` (2 minutes) of recorded audio in which the bundled Silero detector hears no speech in the mix of its channels; a meeting ends on none of these but the last, after `LongSilenceWatch.meetingLimit` (60 minutes). `LongSilenceCore` in `DictationCore/` holds that rule for both lanes; audio the watch cannot read counts as speech. A dictation that starts while a meeting records uses the microphone as is. `isRecording` and `isConnecting` (dictation) and `isMeetingRecording` and `isMeetingConnecting` are published on the main thread. Three clients (capsule, main window, meeting) each keep their own session id and their own idea of the phase.

| Owner phase | Event | Next | Effects |
|---|---|---|---|
| idle | reserve(A) | A opening | open(A) |
| any, owned by X | reserve(A) | unchanged | refuse(A) |
| A opening | opened(A, needs connection) | A connecting | publish, monitorConnection |
| A opening | opened(A) | A live | publish |
| A opening | openFailed(A) | idle | publish, reportStartFailure(A) |
| A connecting | connected(A) | A live | publish |
| A connecting, live | captureEnded(A) | A ended | publish, notifyCaptureEnded(A); audio kept |
| A opening | stop(A) | unchanged | none yet: the stop waits on the queue behind the open, then runs from the phase the open left (the next row, or as not owner after openFailed) |
| A connecting, live, ended | stop(A) | idle, A detached(finishing) | publish, finishAfterTail(A) |
| A opening | cancel(A) | idle | an open the queue has not begun never happens; one under way is closed and its audio deleted as soon as it has opened |
| A connecting, live, ended | cancel(A) | idle | publish, closeAndDiscard(A) |
| A detached(finishing) | tailFinished(A) | removed | the capture closes; resolveStop(A, audio), or resolveStop(A, no audio) with the file deleted when it is shorter than `minimumRecordingDuration` (0.35 s); a file whose samples are on disk behind a header that could not be finished stays for launch recovery |
| not owner | stop(B) | unchanged | resolveStop(B, no audio) |
| not owner | cancel(B), connected(B), captureEnded(B) | unchanged | |

Invariants: a lane is idle exactly when nobody owns it; a session's audio is deleted only by a cancel, a failed open, or a stop whose recording is shorter than `minimumRecordingDuration`; every stop is answered exactly once, with the audio or with none; a capture that ends on its own notifies its owner once and keeps its audio; a stale id never changes another session; the owner's stop, a cancel that closes a capture, a failed open and a capture that ends on its own each publish the flags as idle; every opened capture is closed exactly once.

Illegal before, fixed in the current recorder (it runs its own gate and queue):
- `audioRecorderDidFinishRecording(successfully: false)` took ownership away with `take(ifMatching: nil)`, deleted the file, and notified nobody: owner state "recording", recorder state "idle, audio gone", while the voice-processed path kept the audio and sent `captureStopped`. Both paths now go through one `captureEnded`: the session stays with its owner, the published flags go idle, the owner is told once, and its usual stop returns the audio recorded until then. A standard capture that stopped on its own reports no time, so its length is read from the file, and a header the recorder never finished is completed in place the way launch recovery completes one (`StandardCapture.salvagedDuration`).
- `MeetingSessionController` never listened for a capture that ended, so (meeting: recording, recorder: idle) persisted until the user stopped, and the stop then reported no audio. It now ends the meeting there, queues the audio it has, and says the meeting stopped early. It also shows a microphone that is still connecting, and starts the meeting's clock when audio arrives.
- `cancelRecording` used `workQueue.sync` from the main thread: (main thread blocked, recorder still opening the microphone). Cancel now takes ownership away at once and closes the capture on the queue; a press cancelled before the queue reaches it never opens the microphone.
- The system input went back to the previous device when one recording's stop tail ended, even while the next recording, started inside that tail, was still capturing its own. It now goes back only when no capture is still writing.
- A History recording kept playing through the speakers when a recording started, so the microphone recorded it. Starting a recording now stops it.
- Free space was never read. On a full disk a voice-processed dictation went on listening while every write failed, and a standard recording that stopped on its own was deleted when its header could not be finished. A start is now refused with less than 100 MB free (`AudioRecorder.minimumFreeDiskSpace`), the recorder reads the free space once a second and ends every open recording below that, and the first refused write ends it too. `captureStopped` tells each owner as for any capture that ended, and `AudioRecorder.earlyEnd(of:)` tells it why, so the capsule, the window and a meeting each say the disk is full.

The recorder reaches audio hardware only through `RecordingHardware` (the active microphone, the system input, the standard capture, the voice engine, the start sound, playback, the disk's free space). The app passes `LiveRecordingHardware`; `RecorderLifecycleTests` and `MeetingLifecycleTests` pass scripted hardware and drive the real `AudioRecorder` and `MeetingSessionController` through starts, stops, cancels, a capture that dies, overlapping sessions and a seeded random sequence, without opening a microphone. They prove the recorder's own lifecycle. What `AVAudioRecorder` reports and leaves on disk when a real device disappears was not observed.

## 4. Trigger gesture

`ShortcutManager` keeps only the gesture: `holdMode`, `holdWorkItem`, `pressConsumed`, `pressStartedRecording`, `lastPressDownTime`. Whether a dictation is capturing is asked of the capsule's dictation at each press (`IndicatorViewModel.isCapturing`: it still holds the recorder session it started).

Config: hold-to-record, double-press.

| Event | Condition | Effects |
|---|---|---|
| keyDown | capturing | stop the dictation |
| keyDown | not capturing, double-press on, no first tap inside the interval | none; remember the first tap |
| keyDown | not capturing | start a dictation; start the hold timer if hold-to-record |
| hold timer | press still down | hold armed |
| keyUp | hold armed | stop the dictation, if it is still capturing |
| chord (another key or a click in the first second of the press) | this press started a dictation | cancel it, or take back the notice it showed |

Every keyDown, keyUp and chord first cancels the hold timer. `ModifierKeyMonitor` drops keys, clicks and, for Control + Fn, other modifiers after that first second, so only the release or Esc ends the hold.

Esc reaches `handleEscape` through hot keys registered while the capsule is up, and macOS fires a hot key only with exactly its own modifiers held, Fn included. So besides Esc alone, `RecordingTriggerConfiguration.heldEscapes` gives Esc with the modifiers of each key that can start a dictation. For a modifier key or Control + Fn it is registered once the first second has passed: until then ⌃Esc still belongs to the app in front, and with **Ignore Esc while recording** on the monitor does not count it as a chord.

**Swallowed press (finding 4), fixed.** `ShortcutManager` kept its own copy of the dictation (`activeVm`), cleared only when a press stopped it, Esc cancelled it or the capsule had hidden. While the capsule showed "Processing…", "No microphone" or "Recording failed", or a dictation whose capture had ended on its own, the next press called stop on a dictation that was not recording and did nothing. The copy is gone, so that press now starts a dictation. A press while the earlier words are still being recognized is still answered with "Processing…" (finding 6). Reproduced and pinned by `ShortcutPressTests`.

## 5 and 6. Dictation session (`DictationSessionCore`, planned)

**Today.** `IndicatorViewModel` holds `state` (13 cases), `isConfirmingCancel`, `isFinalizing`, `recorderSessionID`, `dictationGeneration`, `isDeliveryCancelled`, `isCaptureCutShort`, `liveTranscription`, `hideTimer`, `confirmCancelTimer`. `ContentViewModel` holds a second copy for the in-window record button (`state`, `recorderSessionID`, `recordingStartedAt`, `liveTranscription`) and its own stop; both finish through `DictationFinish`, which transcribes, cleans up, saves and, for the capsule, pastes. `IndicatorWindowManager.viewModel` and `LatestDictationGate` hold the rest.

Explicit model (one session):

| Phase | Event | Next | Effects |
|---|---|---|---|
| idle | start in a password field | notice(passwordField) | scheduleDismiss |
| idle | start, an earlier dictation still being recognized or delivered | notice(busy) | scheduleDismiss |
| idle | start, no microphone | notice(noMicrophone) | scheduleDismiss |
| idle | start accepted by recorder | capturing(optimistic) | retire older deliveries |
| capturing | recorder connecting | capturing(connecting) | |
| capturing | recorder live | capturing(live) | |
| capturing | start failed | notice(recordingFailed) | scheduleDismiss |
| capturing(live), past 10 s | cancel requested, confirmation on | capturing(live, confirming) | scheduleConfirmTimeout |
| capturing | cancel (confirmed or not needed) | finished | cancelRecorder, hide |
| capturing | stop, or capture ended on its own | processing(stopping) | stopRecorder |
| processing(stopping) | no audio | finished, or notice(cutShort) | hide |
| processing(stopping) | audio | processing(transcribing) | transcribe |
| processing(transcribing) | text | processing(refining) | refine |
| processing(transcribing) | empty | finished | discard, hide |
| processing(transcribing) | failed | notice(transcriptionFailed) if still newest | keepAudio |
| processing(refining) | text, newest and not cancelled | delivering | save, deliver |
| processing(refining) | text, stale or cancelled | finished | save only |
| processing(transcribing) | text, already cancelled | finished | save only; nothing more is sent to the cleanup provider, and parts sent while recording are cancelled |
| processing(any) | cancel | processing(same, delivery cancelled) | hide |
| delivering | paste failed | notice(pasteFailed or clipboardFailed) | scheduleDismiss |
| delivering | History refused the row | notice(notSaved) if still newest | text on the clipboard, audio put back, scheduleDismiss |
| notice | dismiss timeout | finished | hide |

Illegal today:
- (main window record control "Ready to dictate", hotkey dictation capturing): two owners of one fact (finding 5).
- (`isConfirmingCancel`, state not recording) and (`isFinalizing`, state not decoding) are representable; nothing prevents them.
- Fixed: (`isConfirmingCancel`, confirmation window already over). Only a main-run-loop timer ended the window, so while the main thread was busy past it, or the timer was delivered late, a second Esc still cancelled the recording. `handleCancelRequest` now judges the window by a continuous clock at the press and arms again when it has passed; the timer only clears what the capsule shows. Reproduced by keeping the main thread busy for 17 s inside the old test's wait, which failed with the three errors a loaded combined run had shown, and pinned by `EscapeCancelConfirmationTests`, whose expiry tests move the clock by hand instead of waiting in real time.
- (state recording, no recorder session): reachable after the recorder failure in finding 2.

Finding 6, the three timing windows after a stop. A new press:
- inside the 0.25 s stop tail: recording starts, the older dictation is retired (History only);
- while the older one is in speech recognition: refused with "Processing…", the new speech is not recorded;
- while the older one is in cleanup: recording starts, the older dictation is retired (History only).
"The newest dictation is the one pasted" is a deliberate, tested policy (`LatestDictationDeliveryTests`), so this is recorded, not changed. Recommendation: deliver every stopped dictation, in stop order, and never refuse a recording because a previous dictation is still processing.

**Lost on process death (finding 8), fixed.** A live dictation is still written to History only in `DictationFinish.finish`, after transcription, cleanup and paste, so a quit, crash or force quit before then leaves only the recorder's `<UUID>.wav` file. Launch recovery in `TranscriptionQueue` reads pending rows only, and `AudioRecorder.sweepTemporaryRecordings` deletes unreferenced recordings once they are 24 hours old. Meetings (before `MeetingSessionController.stop` queues them) are written by the same recorder to the same folder under the same `<UUID>.wav` names.

The recorder writes to `temp_recordings` beside History in Application Support (`AudioRecorder.temporaryRecordingsDirectory`). Builds before that wrote to macOS's temporary folder, which macOS empties at every restart, so a restart or power cut lost whatever had not reached History. Launch still reads that earlier folder, so a recording such a build left is recovered.

WorkFlow adopts that audio before the sweep runs, at launch and then daily while it stays open (`RecordingRecovery.recoverThenSweep`). The automatic delete of old recordings finishes first in the same pass, so recovery never sees audio whose row was just deleted. The sweep deletes no file written since this WorkFlow opened, because recovery leaves those to the next launch. The decision is the pure `RecordingRecoveryCore.filesToAdopt` in `DictationCore`; the runner only reads the folders, asks History what it references, and adds the rows.

| Fact about a file in either folder | Adopted | Left in place because |
|---|---|---|
| name | is `<UUID>.wav` | the recorder did not write it |
| History or queue reference | none | a row already owns it |
| last modified | before this process launched | this process may still be writing it, or the date is unknown |
| last modified | after the "recovery active since" date | it predates the first launch of a build that recovers, so an earlier build may have left it after the user deleted its row |
| audio duration | at least 0.35 s (`AudioRecorder.minimumRecordingDuration`), read from the header or, for an unfinished header, found on disk | it is too short to be a recording, or is not readable audio |

**Recovery active since.** Builds before this change left a deleted queued row's audio in the temporary folder: deleting a dictation or meeting row while it was pending or transcribing removed the row and kept the `<UUID>.wav`. Such a file looks exactly like a lost recording, so without a guard the first launch after updating would bring back audio the user deleted. The first launch of a build that recovers therefore stores its own launch date in preferences (`recordingRecoveryActiveSince`, read and written by `RecordingRecovery.activeSince`), and the core adopts only files last modified after that date. On the launch that stores the date it equals the launch date, so no file can be both after it and before the launch: nothing already in the folder is adopted, and those leftovers stay for the 24-hour sweep. Later launches never move the date. If the preference is missing or is not a date on a later launch, that launch stores its own date again and adopts nothing, the safe direction. The date is stored before the other-WorkFlow check, so a first launch that skips the pass still sets it. The runner only reads and writes the preference; the comparison is the core's.

Each adopted file becomes a failed row through `RecordingStore.addFailedDictation`, dated with the file's modification date, with the message "Recovered recording - it was not in History when WorkFlow closed. Select Regenerate to transcribe it." under the usual "Transcription failed" title. Its audio moves into History the way every failed dictation's does, so play, Regenerate and delete treat it like any other failed row. Automatic delete goes by a row's date, which for a recovered row can already be past the chosen age, so it also waits until the row has been in History that long (`RecordingStore.outdated`). Nothing is transcribed, pasted or copied until the user chooses Regenerate, which uses the cleanup filter that was selected at the launch that recovered it. A recovered meeting recording cannot be told apart from a dictation by its file, so it is recovered as a dictation row too.

**Killed while recording.** The recorder fills in a WAV header's RIFF and `data` sizes only when it stops. A process killed mid-capture therefore leaves every sample on disk behind a header that declares none, and the file reads as empty. This is the force quit or crash while dictating, and the meeting that never reached stop. When a leftover file reads as shorter than 0.35 s, or not at all, the pass gives its first 64 KB and its size to the pure `WAVLayoutCore.layout`, which walks the chunks (CoreAudio writes `JUNK`, `fmt `, then a `FLLR` filler up to byte 4096, then `data`) and reports where the samples start, how many whole frames are on disk, and the two size fields a repair must write.

| Declared `data` size | Payload taken as | Repair needed |
|---|---|---|
| 0, 0xFFFFFFFF, or more than is on disk | what is on disk after the chunk header, rounded down to a whole frame | yes |
| anything else | the declared size | only when the RIFF size does not span the `data` chunk or runs past the file |

If at least 0.35 s is on disk and the core adopts the file, `RecordingRecovery.repairHeader` writes those two fields in place, reads the file back with `AVAudioFile` to confirm it now reads as the audio found, and restores the file's date; the row gets the length found and the date the file had before the repair. If the write or the check fails, the original bytes are put back, the file is not adopted and the sweep leaves it for the next launch. A file that already reads correctly (Core Audio itself reads a `data` size of 0xFFFFFFFF, or one larger than the file, up to the end of the file), a file that is not integer PCM WAVE, and a file the core does not adopt are never written to.

A header with 32-bit sizes counts at most 4 GB, so a recording cut off past that (about 18.6 hours with two channels, 2.3 hours with sixteen) has samples that header cannot declare. Core Audio reads such a file up to the 4 GB mark, so the repair declares the whole frames that fit, the row says its end is missing, and no byte of the file is removed: compression leaves a file over 4 GB as it is. A recording that ends normally past 4 GB loses nothing: both recorders, `AVAudioRecorder` and `AVAudioFile`, close it with 64-bit sizes instead, and it is recovered in full (`testACompleteRecordingOverFourGigabytesIsRecoveredInFull`). On a hosted Mac with a virtual input, `AVAudioRecorder` recorded 4.5 GB with sixteen channels at 192 kHz, and all 732 s read back; a higher rate stood in for the hours 16 kHz takes.

Evidence: a child process writing a synthetic tone through `AVAudioFile` with `SpeechFileWriter`'s settings (the voice-processed capture's writer) was killed with SIGKILL after 0.5 s, 2 s and 5 s. Each file held every buffer written, RIFF size 4088 and `data` size 0, and `AVAudioFile` opened it as 0 frames; after the two fields were written it read back in full. `AVAudioRecorder`, the standard capture, grows its file the same way: on a hosted Mac with a virtual input, every sample `GrowingWAVReader` read during a 53 s recording equaled the finished file's. What a kill leaves of it was not observed: it is inferred, not shown.

Invariants (tested in `RecordingRecoveryTests`, `RecordingRecoveryCoreTests` and `WAVLayoutCoreTests`):
- Recovery never deletes a file. A file it does not adopt is not moved, rewritten or redated, and the 24-hour sweep remains the only thing that removes it. The sweep covers only the recorder's own folder, and never a file History uses, one written since this WorkFlow opened, or one recovery chose and could not save. The only bytes it writes are the two size fields of an unfinished recording it adopts.
- Recovery is skipped while another WorkFlow process runs, because an unreferenced file may be one the other process is still transcribing: a build with the same identifier shares the recorder's own folder, and older builds share the temporary one. The sweep is skipped with it, as it is when the launch time or History's references cannot be read, because nothing then says a file is not a lost recording. "Another WorkFlow" is a running application, other than this process, whose bundle identifier is this build's, `com.picturesuo.WorkFlow`, or a legacy identity (`RecordingRecovery.isAnotherWorkFlowRunning`).
- If History cannot say what it references, or cannot save the row, nothing is adopted: a failed save puts the audio back where it was found, for the next launch. A daily pass leaves it there and does not try it again (`RecordingStore.refusedRecordings`, `testTheDailyPassLeavesARefusedRecordingToTheNextLaunch`), so the notice that WorkFlow tries again the next time it opens stays true.
- Only a file last modified after the stored "recovery active since" date is adopted; a file modified exactly at that date is not. The launch that stores the date adopts nothing, later launches do not move it, and a missing or unreadable date is stored again without adopting anything (`testTheFirstLaunchAdoptsNothingAndLaterLaunchesAdoptOnlyNewerRecordings`, `testAMissingOrUnreadableDateIsSetAgainAndNothingIsAdopted`, `testOnlyFilesLastModifiedAfterRecoveryBecameActiveAreAdopted`).
- A second pass adopts nothing: adopted audio has left the folder, or is referenced by its row when it could not move.
- Deleting a History row also deletes its audio that is still in the recorder's folder (a queued row, or audio kept there after a failed move), so launch recovery never brings back a recording the user deleted (`testDeletingARowDeletesItsTemporaryAudioSoItIsNeverRecovered`).

Queued imports were already recovered and still are, because they get a pending row through `TranscriptionQueue.addFileToQueue`, though only once the file has been copied into History's folder (see Limits). A dictation stopped while the queue is transcribing no longer takes a pending row: it is recognized beside the queue and saved by `DictationFinish`, so until then launch recovery covers it like any other dictation.

**Nothing discarded comes back.** Recovery turns every leftover recording into a row, so a path that drops a recording must delete its file. Every owner of a temporary recording was followed to its end:

| Outcome | Owner, or where the file is deleted |
|---|---|
| Dictation pasted, copied or saved | History row (`DictationFinish.finish`, audio moved by `keepTemporaryRecording`) |
| Esc while recording | deleted (`AudioRecorder.performStop(discard:)`) |
| Esc after stop, or superseded by a newer dictation | History row, not pasted |
| Too short, no speech, or cleanup returned nothing | deleted (`AudioRecorder.stopRecording`, `DictationFinish.finish`) |
| Ended by a full disk that left its header unfinished | stays for launch recovery (`AudioRecorder.discardTooShort`), which nothing else owns |
| Refused with "Processing…" at the press | nothing was recorded |
| Recognizer failed | failed row (`RecordingStore.addFailedDictation`) |
| History refused the row, recognized or not | put back where it was recorded, for launch recovery (`RecordingStore.putBack`) |
| Transcription cancelled | deleted (`DictationFinish.finish`) |
| Main-window recording, each of the above | same owners, through the same `DictationFinish.finish`, never pasted |
| Meeting stopped | pending row; cancelled or too short: deleted |
| Queued dictation with no speech | row and file deleted (`TranscriptionQueue.processRecording`) |
| Row deleted while queued or after a failed move | deleted with the row (`RecordingStore.finishDeleting`) |
| Capture failed to start | deleted (`AudioRecorder`) |

One outcome leaves an unowned file on purpose: when `addFileToQueue` cannot save the pending row for a stopped dictation or meeting, the audio stays so that the next launch recovers it. The user did not discard it.

Limits, by decision:
- A dictation whose process dies after its audio has moved into History's folder but before its row is saved is not recovered, and that file is never removed. Between the move and the row in `DictationFinish.finish` only the paste gate, the synchronous paste (a pasteboard write and a posted Cmd+V, no model call and no wait) and building the row's evidence run, and the row is then inserted by an unstructured task; cleanup runs before the move. The window is milliseconds, the text has usually been pasted by then, and the scan is deliberately not widened to History's folder for it.
- An import whose process dies while its file is being copied into History's folder leaves no row and a partial file there that is never removed; the person's own file is untouched, so they can import it again. The scan stays out of History's folder here too. A copy that fails while the app runs is removed.
- A recording the user meant to discard by force-quitting comes back as a recovered row; they delete it from History like any other.
- An older WorkFlow build still being used alongside this one can leave a discarded file that this build then recovers, because that build does not delete a deleted row's temporary audio. The "recovery active since" date covers only what was left before this build first launched.
- A recording lost before the first launch of a build that recovers is not recovered; it is deleted by the sweep at 24 hours, as before this change.
- A launch where History's own file cannot open skips both recovery and the sweep, since only that file's rows can say which recordings are still used.
- Only one WorkFlow of an identity runs at a time (`SingleInstance`), so another one is an older build or an earlier identity. While one is running, a launch or daily pass adopts nothing and sweeps nothing, and the files wait for the next pass that finds no other one open.
- A recording that no launch can save stays in the recorder's folder, because nothing else would keep it. Each launch says so in the main window, where **Show in Finder** selects the file, whether History refused its row or its header could not be finished (`testALaunchNamesExactlyTheRecordingsItCouldNotAdd`).

## 7. Transcription queue and engine reservation (suspected only)

**When History refuses a write.** No recorded audio is deleted, finished text goes on the clipboard, and the person is told (`UnsavedHistoryTests`):

| What was refused | Audio | Said where |
|---|---|---|
| a finished dictation or window recording, recognized or not | back where it was recorded, so the next launch tries again | the main window's notice (`RecordingStore.saveFailure`), and the capsule for a shortcut dictation |
| a stopped meeting's row | stays where it was recorded, so the next launch tries again | the meeting's alert and menu bar title |
| the row of a meeting ended by quitting WorkFlow | stays where it was recorded, so a recovered row returns at the next launch; the meeting's name and its automatic transcription are lost | nowhere before WorkFlow closes; the recovered row says it was not in History |
| a waiting row's result | with the row | the main window's notice |
| an imported file's row | WorkFlow's copy is removed, and the person's own file is untouched | the main window's failed-import notice (`TranscriptionQueue.importFailures`) |

For failed saves the main window shows one notice, about the newest refusal, and counts the ones before it until it is dismissed. Unsaved text goes on the clipboard at once, unless an app may still be reading a paste; then it waits for that paste to end (`ClipboardUtil.keepOnClipboard`): 1.5 seconds after the paste, or, when the earlier clipboard is to come back, 1.5 seconds after an app reads the words, or 10 seconds if none does.

A waiting row whose result is refused stays pending. The queue leaves it out until the next launch (`unsavedRecordingIds`), so it is transcribed once, not over and over, and the rows behind it still run.

A row another process finished meanwhile keeps its audio and transcript: the queue stops when it finds the row completed, and progress or a failure is never written over a finished row (`SharedHistoryTests`).

`TranscriptionQueue`: `isProcessing`, `currentRecordingId`, `cancelledRecordingIds`, plus each row's database `status`; a regeneration is marked by the request stored in the row's `regeneration` column, and its text, filter and learned preferences change only when the new text is written. A row an older version left waiting has no request and is recognized by its text. `TranscriptionService`: `currentEngine`, `engineLoadTask`, `engineLoadGeneration`, `transcriptionTasks`. Both are covered by focused tests and showed up in no crash, trace or benchmark. Not changed.

The engine is reserved per `TranscriptionLane`. `live` holds speech a person is waiting for (a shortcut dictation or a recording made in the window) and `queue` holds saved audio (meetings, imported files, regenerations). Requests in one lane run one at a time; the two lanes run side by side (`transcribeLiveAudio`). Parakeet gives the live lane recognizers of its own on the loaded models. So the shortcut is refused with "Processing…" only while an earlier dictation is still being recognized or delivered, never because of queue work (`DictationBesideQueueTests`, `DictationBesideMeetingModelTests`). Published progress and the engine's cancel belong to the queue lane.

## History list (`RecordingHistoryModel`)

Already close to explicit (query, generation, offset, loading, canLoadMore). The benchmark had shown the view layer around it, not its state, was the slowest thing a user touches: opening History with 1,200 rows cost 524 ms at the median with a main-thread stall of 250 ms or more on every open, and a search keystroke cost 518 ms beyond the debounce (the before numbers in [perf/baseline.md](perf/baseline.md)). That view and layout work has since been removed without changing how rows look: the window takes a constant-size minimum instead of measuring its tree, search text and the history model are observed separately so typing and paging no longer re-render the whole window, the previous rows stay on screen while a new page loads, and rows are grouped by day once per change.

PR #10's search change scrolled the first result under the pinned day header; it was fixed in PR #12 and is pinned by `HistorySearchScrollTests`. The numbers are in [perf/before-after.md](perf/before-after.md).
