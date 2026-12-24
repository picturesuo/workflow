# Changelog

## Unreleased

- Start a dictation when the shortcut is pressed while the capsule still says Processing…, No microphone or Recording failed, or after a recording that ended on its own: that press did nothing before, so it took a second one.
- Keep test copies out of Privacy & Security: a build under any identifier but WorkFlow's own no longer adds itself to Accessibility or Input Monitoring, or opens their dialogs, when it launches, runs tests or takes a dictation. Pressing Grant in the app still asks, and the installed WorkFlow asks as before.
- Show the main window's toolbar in full screen: the page title, search, filter, record control, More and the inspector button were hidden under an empty bar.
- Center the toolbar title on pages without a count, such as a filter's page, Words, Apps and Learn: it sat about 7 points above the filter chip and record button.
- Look up names WorkFlow doesn't know: with **Look up new names** on (Words, off by default), a capitalized word in neither the dictionary nor Words is sent after the paste, with only its sentence, to Claude for one web search. The spelling it finds is written into that History item and added to Words, so the next dictation has it right. It needs a Claude key, costs about $0.01 a name, looks each name up once, and stops at 100 names a month.
- Compress older recordings by itself: WorkFlow now rewrites finished recordings still kept as WAV as AAC in the background, however old, a few seconds after launch, one at a time. Recordings with more than two channels, unreadable ones and those too short for AAC to be smaller stay WAV. Each copy is read back in full before its WAV is removed, and a pass cut short by quitting carries on at the next launch. Settings → Storage loses the Uncompressed recordings row and its Convert… button, and Compress new recordings is now Compress recordings. AAC is lossy, so this cannot be undone; turn the setting off before updating to keep your WAV files.
- Keep "um", "uh", "er" and "hmm" out of English dictations in every filter: WorkFlow deletes any the model leaves, and any in the original transcript when cleanup fails or the cost stop is reached. Every filter now also asks the model to drop false starts and repeated takes and to join a sentence that a pause split. Auto uses Everyday when unsure until you choose another filter, instead of the filter in use when you turned it on; a filter you already set stays.
- Simplify Auto and the filter pages: larger text, far fewer words, and the main action first. Auto starts with its switch, the When unsure filter and Try a sentence, with How Auto chooses and Math settings folded below. A filter's page shows the written example with Use beside its name, and folds the spoken original, the rules, Teach from file and Auto conditions. New filter's Create is now Draft. No setting, saved filter or stored data changes.
- Say when Move to Vocabulary cannot move a word: with Vocabulary full at 500 words, the button on a filter's page kept the word and showed nothing. The page now says nothing was moved, why, and how to make room.
- Simplify Learn: one box to paste text or drop a file, larger text and fewer words. Learn is now Suggest rules, with the filter, provider and model shown beside it, and WorkFlow asks before writing goes to a provider that isn't on your Mac: Send, Match only or Cancel. The Finished folder is now called the watched folder. What is sent, kept and learned is unchanged.
- End a dictation on its own when the Mac goes to sleep or the lid closes, and after 2 minutes in which the speech detector hears no speech, keeping its audio and pasting its words like a stop. A quick tap starts a dictation that listens until the next press, and one stray tap had kept the microphone on for days. Meetings keep recording.
- Paste a saved filter's dictations in its own style, such as Georgia 12 pt bold dark red for class answers: set the font, size, color, bold and italic on the filter's page, or press Use Copied Style to read them from an answer already formatted in Docs or Word. Google Docs and Slides in Chrome or Safari and Word get the styled text, Pages gets it on an empty line, and PowerPoint keeps the bold with the slide's own font, size and color; every other app still gets plain text, and the earlier clipboard comes back with every type it held.
- Send a saved filter's rules when you pick it under Regenerate With in History: the rules you wrote for it, the ones it keeps from Teach and what it learned from your edits now go with the cleanup request, as they do for a new dictation. Before, only its instructions were sent, and a filter given another filter's old name could send that filter's rules instead.
- Keep a dictation's icon and title in History after Regenerate: its row turned into an imported file's, with a waveform icon and the audio file's internal name as the title. Rows already regenerated read correctly again.
- Paste a dictation while a meeting is transcribed: once a meeting has stopped and is being transcribed, or while an imported file or a regenerated row is, the dictation shortcut still records, and the dictation is transcribed and pasted right away instead of showing Processing… or waiting behind that work and going only to History.
- Dictate while a meeting records: the dictation shortcut works for the whole meeting, a meeting can start while you dictate, and stopping one leaves the other recording. Both are saved, and the meeting's recording keeps what you dictated. If the microphone goes away, both end and keep their audio.
- Start a meeting from a large red Start meeting button at the top of Meetings, in one click under the name beside it, with no name dialog. While it records, the top of Meetings shows its clock and Stop and save. Start Meeting Recording in More now opens Meetings with the name ready instead of a name dialog, and the menu bar's Start Meeting Recording opens Meetings there instead of starting a recording at once; it still stops a meeting that is recording.

## 0.6.0 — 2026-12-11

- Ship releases before a paid Apple Developer Program membership: `Scripts/package-release.sh` gains a self-signed mode (`WORKFLOW_RELEASE_MODE=self-signed`) that signs only with WorkFlow's own pinned certificate and skips notarization, and every release now writes a Homebrew cask for `brew install --cask picturesuo/tap/workflow`. The notarized route is unchanged for later. WorkFlow.app now carries `LICENSE` and `NOTICE`, and packaging refuses an app without them.
- Let Auto pick a filter from where you dictate: each saved filter can list Use in apps, optionally with words the focused window title must have (such as Google Chrome with HW for a Google Docs homework file), checked right after a hand pick and before math or Auto words. WorkFlow reads the title through the Accessibility access it already has for pasting, keeps it in memory for that dictation, and History records the rule that matched, never the title. Each filter's page edits its Use in rules, and Auto's page draws the new check and lets Try a sentence name an app and window title.
- Let you resize the main window's inspector, the Written and Heard pane, by dragging its left edge from 240 to 420 points, and drag it away; bring it back from the toolbar, View → Show Inspector (⌥⌘I), or a drag from the window's right edge. WorkFlow remembers its width and whether it shows.
- Train a filter from finished work on its page: import or drop many PDF, Word, OpenDocument, RTF, Markdown or text files at once; each runs Learn's matching for that filter only and, after one yes per provider, sends its first 20,000 characters in parts so the provider proposes style rules to approve; approved rules show in What it asks for tagged with their file, each file lists what it taught, and removing a file takes it back. This card replaces the drop strip on a filter's change box and the Learned card's link to Learn.
- Show on each filter's page what it asks for, every rule cleanup sends with it tagged with where it came from (written by you, a filter setting, learned from your edits or from a named file, built in), and how much it changes: the share of words that differ between Heard and Written over its newest 20 dictations, which the Filters overview's cards repeat.
- Let AI cleanup survive one provider hiccup: every provider gets one second try on a rate limit, server error or dropped connection, inside the timeout it already had (a request that timed out has no time left and is not retried); when one part of a long dictation still fails, the other parts stay cleaned and only that part keeps the words as spoken; Ollama keeps the model loaded for 30 minutes after a cleanup instead of 5; and History marks a dictation Partly cleaned or Original kept with the reason, which `docs/perf/cleanup-fallback.md` shows how to count.
- Explain Auto on its page: its four checks in order, filled in with your sensitivity, filters, Auto words and When unsure filter, and a Try a sentence field that shows which filter Auto picks for typed words and why, on the Mac, saving and sending nothing.
- Learn from both dictations in a finished document or Finished folder file when you deleted the opening words of the second one, or the closing words of the first, instead of reading the pair as one repeated take and learning from neither.
- Draw WorkFlow's icon at full size on macOS 26 wherever it is 16 to 32 px, such as Finder's list view, without the light gray frame macOS put around it there.
- Color the recording capsule from Settings → Dictation: Default, your Mac's accent, eight accent colors or any custom color, on the waveform or the whole capsule, drawn in tones that stay readable; Increase Contrast keeps the standard look.
- Give AI cleanup your 50 newest vocabulary spellings to prefer, for every provider, and add an off-by-default switch that lets Parakeet check the audio against your vocabulary with a second, 98 MB model.
- Rename Settings' Provider & Cost pane to AI and lead it with plans you already pay for: Sign in with ChatGPT to run cleanup, Create with AI, and Learn on your ChatGPT plan's allowance, or use a Claude Max, Ultra, or Team plan's monthly API credits through a guided key setup. When a plan's allowance runs out or its sign-in ends, dictations keep their original transcript and Settings links to Manage usage or asks you to sign in again. Pay-per-use providers and the Bedrock monthly stop are unchanged.
- Give filters one home in the main window: the sidebar lists every filter with its icon under Filters, an overview shows them as cards with what each learned and how often it ran this week, and each filter has a page to change it by typing or dropping writing, try a draft before saving, edit its Auto words, and see what it learned and its recent dictations. Words, Apps and Learn get pages of their own, and Settings keeps Dictation, AI and Storage.
- Give WorkFlow a new icon, a white wave W on a black rounded square, drawn from vectors at every size in the Dock, Finder, the menu bar, and the main window.
- Watch one Finished folder: new or changed files are matched against all of History on the Mac with a badge, one Learn teaches from every pending file with the newest copy of each dictation winning, Learn can wait for a click or run on its own, and words a saved filter's finished work uses far more than the rest of History are offered as Auto words to approve.
- Let Auto recognize math and science dictations on the Mac and send them to a math filter, with a Math & science starter that writes every quantity as digits, a sensitivity choice, your own subject and everyday words, and the reason in History.
- Keep new History recordings as AAC once transcribed (about a fifth of the WAV size), convert older recordings from Settings with their count and size shown, never touch a transcript while doing so, and remove unused speech models with their size from Settings.
- Protect active meetings and newer recordings from rejected or stale dictation shortcuts, and return canceled microphone connections to the ready state.
- Keep older dictation completions from hiding a newer recording, and isolate queued transcription cancellation from other active dictations.
- Preserve queued audio across interrupted saves, keep missing-audio items visible as failures, and cancel pending work after committed history deletion.
- Commit history deletion before removing audio, stop playback for deleted items, and show an error if deletion fails.
- Retain loaded history depth during refresh, search punctuation literally, and limit recording-clock and playback updates to the controls that need them.
- Redesign the resizable main window with a clear History heading, compact recording controls, visible recording actions, and metadata that wraps at narrow widths; fix the onboarding title being invisible in light mode.
- Keep active searches when history updates, ignore stale search responses, and make failed history loads retryable.
- Give new dictations and imports unique audio filenames, and refuse to overwrite an existing recording when saving.
- Keep history usable during model loading, separate meeting and dictation controls, show recording/save failures, and preserve short multiline transcripts in full.
- Label the main record control for VoiceOver, align Debug and test builds with the documented macOS 14 minimum, and make model/dependency attribution explicit.
- Keep transcript text, dropped-file paths, and provider error payloads out of diagnostic logs.
- Leave a failed targeted paste on the clipboard and show a visible recovery message instead of redirecting it into another app.
- Simplify the source install instructions, fix README casing for case-sensitive clones, clarify Bedrock access troubleshooting, and separate deterministic tests from interactive UI tests.
- Make the first-run shortcut truthful: new users get the permission-free key combination by default, while `Fn`/globe is a visible onboarding choice with Input Monitoring guidance and automatic hotkey activation after permission is granted.
- Show model download sizes, percentage progress, and a clear ready state during onboarding.
- Give WorkFlow its own macOS bundle identity while non-destructively copying preferences and History/models and securely moving provider credentials from earlier Chat and GlowScribe installs.
- Move legacy provider credentials in the background at launch and retry stale Keychain-item cleanup without blocking the app window.
- Explain the one-time macOS permission re-grant required after the identity migration.
- Keep the release checks covering first-run shortcut behavior and Escape protection.

## 0.5.1 — 2026-08-23

- Add an accessible **Ignore Esc while recording** setting so accidental Escape presses cannot discard an active dictation.

## 0.5.0 — 2026-08-22

- Add Homework, Technical, and Everyday cleanup modes with distinct grounded rewriting contracts.
- Add local source-to-final token estimates, per-dictation History badges, and monthly cross-mode efficiency comparisons.
- Keep provider billing tokens separate from local efficiency estimates and exclude failed cleanup fallbacks from comparisons.

## 0.4.0 — 2026-08-22

- Rename the visible app and executable to WorkFlow with an independent purple waveform identity while retaining the existing bundle identifier for permission and data continuity.
- Upgrade FluidAudio from 0.15.4 to 0.15.6 and pass the selected language into Parakeet v3.
- Make cold-start dictation wait for model loading and accept short commands down to 350 ms.
- Serialize `Fn` press/release state and use one global, one-shot paste gate so an older async result cannot overwrite the newest dictation.
- Keep each configured cleanup provider on a reusable HTTP session and reduce short-dictation output allowances.
- Add a default $0.25 monthly Bedrock estimated-cost stop with local fallback and History status.
- Add VoiceOver labels and hints to primary history, settings, cleanup, and shortcut controls.
- Add immediate-use, agent-assisted setup, cost, privacy, and notarized-release documentation.
