<p align="center">
  <img src="docs/chat-icon.png" width="144" height="144" alt="WorkFlow icon: a white wave W on a black rounded square">
</p>

<h1 align="center">WorkFlow</h1>

<p align="center">
  Hold <kbd>Fn</kbd> or a shortcut, speak, and get text written the way you want.
</p>

WorkFlow is my personal Mac dictation and meeting-transcription app, built by [Ben Suo (picturesuo)](https://github.com/picturesuo) and published open source (MIT) so you can fork it and adapt it to how you write. There's no WorkFlow subscription. Speech-to-text runs on your Mac with Parakeet or Whisper, so transcription needs no account and has no API fees. Optional AI cleanup rewrites what you said through a ChatGPT or Claude plan you already pay for, or a provider you pay per use.

<p align="center">
  <img src="docs/main-window-listening.png" width="700" alt="WorkFlow's main window while listening: a sidebar with History, Meetings and filters that each have their own icon; History in the middle with a live Listening row above three cleaned-up dictations; an inspector showing the selected dictation's written words with the words cleanup changed marked; and a toolbar with search, the Auto filter chip, a running timer and the record button with a stop square">
</p>
<p align="center"><sub>The main window from the current source, rendered offscreen by the test suite in a synthetic listening state at its opening size. The dictations, times, and figures are synthetic; no microphone or live speech was used.</sub></p>

## What it costs

**If you dictated continuously for 30 days**, around the clock, with cleanup on Amazon Bedrock's Nova Micro, AWS would charge roughly **$1.60-$2.35** for cleanup at its current price. Transcription on your Mac has no API fees.

- That's a rough estimate of the provider's cleanup charge only, not a quote or a promise. Hardware and electricity aren't included, mode, language, and model change it, and WorkFlow isn't built to record nonstop.
- By default WorkFlow pauses Bedrock cleanup once its own estimate for the month reaches $0.25, about 3-5 days at that pace. The stop is WorkFlow's estimate, not an AWS billing cap.
- With **Sign in with ChatGPT**, cleanup draws on your ChatGPT plan's allowance instead of a bill. Claude Max, Ultra, and Team plans include monthly API credits WorkFlow can use through a key from the linked organization.
- OpenAI and Anthropic API keys bill at their own rates, which WorkFlow doesn't estimate or cap.

The math, one real month, and plan terms are in the [quickstart](docs/QUICKSTART.md#what-it-costs).

## Features

- **Time saved while you talk.** The main window shows this month's minutes saved and how many times faster than typing, counted from your estimated active speech, so pauses, thinking, and waiting for text aren't counted. The typing speed it compares with is in Settings.
- **Custom filters and Auto.** Tell cleanup how a class, job, or app wants text written, in your own words or drafted with AI. Auto picks a filter from where you dictate (a filter's Use in apps, optionally with words the window title must have, such as Google Chrome with HW for Google Docs homework), then from trigger phrases, and sends dictations that clearly sound like math or science to a math filter, on your Mac, with no extra request. The window title stays in memory and History keeps only the rule that matched; Auto's page lays out its checks and lets you try a sentence and a window title.
- **Paste in a filter's style.** Give a filter a font, size, color, bold and italic, or copy them from an answer already formatted in Docs or Word, and its dictations paste styled into Google Docs and Slides in Chrome or Safari, Word, and Pages on an empty line. PowerPoint keeps the bold and uses the slide's own font, size and color. Other apps get plain text.
- **Learn from finished writing.** Drop a file or paste text you finished on **Learn**, pick a filter next to **For**, and press **Suggest rules**: it suggests style rules for you to keep or skip, and keeps small style preferences it can check against your edits, each one reversible. A watched folder teaches every filter, and words a filter's finished work keeps using are offered as Auto words for you to approve. On a filter's page, **Teach from file** reads many files at once, and a rule you type is used every time that filter cleans up.
- **Your plan or your own key.** Sign in with ChatGPT to use your ChatGPT plan, or use a Claude plan's monthly API credits. Pay-per-use Amazon Bedrock, OpenAI, and Anthropic are built in, plus Azure OpenAI, local Ollama, or any OpenAI-compatible API.

Cleanup rewrites what you said and never answers it, a rate limit, server error or dropped connection gets one second try, and a failed or unsafe rewrite gives you your original transcript; in a long dictation sent in parts, only the failed part keeps its original words. How each feature works is in the [quickstart](docs/QUICKSTART.md).

## Make it yours

WorkFlow is shaped around one person's writing, so the best way to get the features you want is to fork it and change it. Much of it is already adjustable in Settings:

- **Custom filters:** Filters in the main window's sidebar. Describe one or add a sample file of writing in its style, then Draft, or write your own. The pages live in `OpenSuperWhisper/MainWindow/FilterPages.swift`.
- **AI:** Settings > AI. Providers are listed in `OpenSuperWhisper/Services/CleanupProvider.swift`.
- **Vocabulary:** Words in the main window's sidebar, for names and terms the recognizer gets wrong. Exact phrases are replaced on this Mac, and AI cleanup is asked to prefer the 50 newest spellings. **Help Parakeet hear these words** (off by default) also checks the audio against them with a second, 98 MB model; see `docs/perf/vocabulary-boosting.md` for what it gains and costs. **Look up new names** (off by default) finds the spelling of a name WorkFlow doesn't know with a Claude web search and adds it to Words.
- **Shortcut:** Settings > Dictation > Shortcut.

Bug reports and focused bug fixes are welcome; see [CONTRIBUTING.md](CONTRIBUTING.md).

## Privacy

Audio never leaves your Mac. With cleanup on, only transcript text, the filter's and app's rules, and your 50 newest vocabulary spellings, with their Heard as words, go to the one provider you pick. Once a cleanup has reached that provider, each later dictation that will be cleaned up opens the connection to it when you press the shortcut: an empty `HEAD` request to the provider's address, with no key, cookie or text, so the cleanup at the end of the dictation does not wait to connect. It is not sent for an app whose cleanup is off, for a provider on your Mac, or after a monthly Bedrock limit is reached. **Look up new names**, off until you turn it on, sends a name WorkFlow doesn't know and the one sentence it was said in, up to 300 characters, to Anthropic with your Claude key for a web search, whichever provider does your cleanup; never for an app whose cleanup is off. **Draft** on the New filter page shares your request and the first 4,000 characters of any sample file. Learning from a watched folder shares only the short matched edits with a few words around each, and checking the folder shares nothing; documents are read on your Mac and not stored. **Learn** and **Teach from file** send the same matched edits and, once you say yes for that provider (and for Ollama or an OpenAI-compatible server, that address), the first 20,000 characters of each file or pasted text in parts to propose rules; they keep each file's name and approved rules, never its text. New dictations keep their original transcript on your Mac until you delete them. Keys live in macOS Keychain, and credentials and transcripts are never logged.

## Install

With [Homebrew](https://brew.sh), on an Apple Silicon Mac with macOS 14 or newer:

```bash
brew install --cask picturesuo/tap/workflow
```

Then open WorkFlow from Applications and allow Microphone and Accessibility. `brew upgrade` installs new versions and keeps those permissions.

WorkFlow's releases are signed with WorkFlow's own certificate but are not notarized by Apple, because that needs a paid Apple Developer Program membership. The Homebrew cask removes macOS's download mark so WorkFlow opens without a warning. If you download the archive from Releases instead, macOS says it could not verify WorkFlow: choose **Done**, then System Settings → Privacy & Security → **Open Anyway**, once per version. See the [quickstart](docs/QUICKSTART.md#install) for those steps.

### From source

The steps below build `master`. Hand this to a coding agent on your Mac:

```text
Install WorkFlow from https://github.com/picturesuo/WorkFlow by following
docs/AGENT_SETUP.md in that repository. Clone with submodules, install the
build dependencies, run the focused tests, then run Scripts/install-local.sh
and open /Applications/WorkFlow.app. Never ask me for an API key: I will type
it into WorkFlow's secure settings field myself. Leave Apple signing identity,
Microphone, Accessibility, and Input Monitoring approvals to me.
```

By hand:

```bash
git clone --recurse-submodules https://github.com/picturesuo/WorkFlow.git
cd WorkFlow
brew install cmake libomp rust
./Scripts/install-local.sh
open /Applications/WorkFlow.app
```

Requirements: Apple Silicon, macOS 14 or newer, Xcode, Homebrew, Rust, and Git. macOS 26 needs an Apple-issued signing identity so microphone permission works. See the [quickstart](docs/QUICKSTART.md) for permissions and provider setup.

## Uninstall

```bash
brew uninstall --zap --cask workflow
```

This removes WorkFlow and moves its History, recordings, settings and caches to the Trash, with those from its old names, Chat and GlowScribe. Without `--zap`, only the app goes. Without Homebrew, move WorkFlow to the Trash, then everything named `com.picturesuo.WorkFlow`, `com.picturesuo.Chat` or `com.picturesuo.GlowScribe` in `Application Support`, `Caches`, `HTTPStorages` and `Preferences` in `~/Library`.

These stay either way:

- **API keys and the ChatGPT sign-in**, in Keychain. Before uninstalling, use **Remove Key…** and **Disconnect…** in Settings > AI; afterward, search Keychain Access for `com.picturesuo` and delete what it finds.
- **Parakeet speech models**, in `~/Library/Application Support/FluidAudio`. Other apps may use this folder; delete it if none do.
- **Audio from a recording that was cut off**, if any, in `$TMPDIR/temp_recordings`.
- **Any WorkFlow rows in System Settings**, under Privacy & Security and Login Items.

## Development

<details>
<summary>Headless test command</summary>

```bash
WORKFLOW_TEST_BUNDLE_ID="com.picturesuo.WorkFlow.fmtest.run$$"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
xcodebuild test \
  -scheme OpenSuperWhisper \
  -derivedDataPath build \
  -destination 'platform=macOS,arch=arm64' \
  -only-testing:OpenSuperWhisperTests \
  -skip-testing:OpenSuperWhisperTests/ClipboardUtilPasteIntegrationTests \
  -skip-testing:OpenSuperWhisperTests/ClipboardUtilKeyboardLayoutTests \
  -skip-testing:OpenSuperWhisperTests/KeyboardLayoutProviderTests \
  -skip-testing:OpenSuperWhisperTests/IndicatorWindowGeometryTests/testWindowKeepsPanelSizeAfterPresent \
  -skip-testing:OpenSuperWhisperTests/ClipboardRestoreTests/testMissingTargetDoesNotRedirectPasteAndKeepsTranscriptOnClipboard \
  CODE_SIGNING_ALLOWED=NO \
  PRODUCT_BUNDLE_IDENTIFIER="$WORKFLOW_TEST_BUNDLE_ID"
```

The skipped suites launch TextEdit, switch the keyboard layout, or show a panel, and the skipped `ClipboardRestoreTests` case overwrites the system clipboard; run them interactively, by hand. The separate bundle identifier keeps the test host out of WorkFlow's own preferences, and the shell PID suffix gives each run its own preferences domain so concurrent runs do not overwrite each other. Pass the same `WORKFLOW_TEST_BUNDLE_ID` to `build-for-testing` and `test-without-building` when you split the steps. Releases follow [docs/RELEASING.md](docs/RELEASING.md).

A build whose identifier isn't `AppIdentity.bundleIdentifier` never asks macOS for Accessibility or Input Monitoring by itself, so test copies add nothing to Privacy & Security. To allow one, press **Grant** in the app; if you add it there with **+** instead, reopen it. A fork with its own identifier should set it in both `AppIdentity.bundleIdentifier` and the target's `PRODUCT_BUNDLE_IDENTIFIER`.

The pure state-machine cores in `DictationCore/` have their own fast suite: `swift test --package-path DictationCore` (add `--sanitize=thread` for Thread Sanitizer). The flow benchmark is in `Scripts/perf/`, and its numbers are in [docs/perf/baseline.md](docs/perf/baseline.md). How often cleanup kept the words as spoken is read from History with the queries in [docs/perf/cleanup-fallback.md](docs/perf/cleanup-fallback.md).

</details>

## License

MIT, see [LICENSE](LICENSE). WorkFlow started from [Starmel/OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper) under the MIT license and keeps its copyright notice; OpenSuperWhisper's commit history and contributors are in that repository. [zachlatta/freeflow](https://github.com/zachlatta/freeflow) informed WorkFlow's pipeline research. The WorkFlow changes built on that foundation, including AI cleanup and its providers, custom filters and Auto, Learn from finished writing, and time saved, are my own work. See [NOTICE](NOTICE). Security reports: [SECURITY.md](SECURITY.md).
