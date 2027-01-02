# WorkFlow quickstart

## Install

On an Apple Silicon Mac with macOS 14 or newer:

```bash
brew install --cask picturesuo/tap/workflow
open -a WorkFlow
```

`brew upgrade` installs new versions and keeps the permissions you granted.

**Without Homebrew:** download `WorkFlow-VERSION-macOS-arm64.zip` from [Releases](https://github.com/picturesuo/WorkFlow/releases/latest), open it, and drag WorkFlow to Applications. WorkFlow isn't notarized by Apple, so macOS stops it the first time you open each version:

1. Open WorkFlow and choose **Done**.
2. Open System Settings → Privacy & Security and scroll to Security.
3. Choose **Open Anyway** next to WorkFlow, choose it again, and enter your login password.

**From source:**

```bash
git clone https://github.com/picturesuo/WorkFlow.git
cd WorkFlow
./Scripts/install-local.sh
open /Applications/WorkFlow.app
```

If the installer finds no Apple-issued signing identity on macOS 26 or newer, open Xcode → Settings → Accounts, add an Apple Account, choose **Manage Certificates**, create an **Apple Development** certificate, and run it again. A coding agent can do the terminal steps by following [AGENT_SETUP.md](AGENT_SETUP.md).

Upgrading from Chat or GlowScribe copies your settings, History and keys once. The old folders stay until you remove them in **Settings → Storage**.

## Permissions

- **Microphone** records your speech.
- **Accessibility** pastes the text, reads the front window's title while Auto is on, and checks whether a password field has focus.
- **Input Monitoring** is needed only for `Fn` or another single-key shortcut.

If Microphone or Accessibility is off, or your shortcut needs Input Monitoring, a notice at the top of the window offers **Enable**.

## Dictate

1. In setup, keep `Option`+backtick or choose `Fn`, and download the Parakeet v3 speech model (about 483 MB).
2. Put the cursor in any text field, hold the shortcut, speak, and release. A quick tap keeps listening until the next tap.
3. Leave the cursor there until the text appears.

A small capsule shows that WorkFlow is listening. Drag it anywhere; double-click it to put it back for the next dictation.

- **Cancel:** press Esc. After 10 seconds of recording, press it twice. Esc after you stop keeps the words in History and pastes nothing.
- **Short dictations** of 8 words or fewer skip AI cleanup, so they paste sooner.
- **Password fields** aren't recorded, if the app tells macOS the field holds a password. Terminal's password prompt doesn't.
- **If recording is cut short,** because the microphone disconnects, the Mac sleeps, the screen locks, the disk fills, or 2 minutes pass without speech, WorkFlow keeps and delivers what it has.

You can also record with the button in the main window's toolbar. Those words go to History and aren't pasted.

Cleanup rewrites what you say and never answers it: a question comes back as that question. If cleanup fails or changes your meaning, you get your original words.

## Filters

A filter decides how cleanup writes. Four are built in:

- **Everyday:** light cleanup in your voice
- **Technical:** compact instructions for computers and coding agents
- **Homework:** complete explanations, with quantities as digits
- **Writing:** your own voice for essays and posts

Auto adds a fifth, **Math & science**, to your saved filters. When Auto picks it, every quantity becomes digits. Delete it and Auto stops picking it.

Pick one with the filter chip in the toolbar or **Filter** in the menu bar. While Auto is on, your pick is used for the next dictation, then Auto chooses again.

### Let Auto pick

Auto is on by default. Open **All filters** in the sidebar for its switch, **Choose automatically**, and the filter it uses **When unsure**. **Try a sentence** shows what it would pick and why. Auto checks, in order:

1. The filter you picked by hand.
2. A filter's app, with words from the window's title if you set any, such as Google Chrome with "HW".
3. A filter's Auto words: at least two in one dictation.
4. What it learned from each filter's examples, when it is at least 60% sure.
5. Otherwise, the filter for **When unsure**.

If Auto picks wrong, choose the right filter under **Regenerate With** in History, and Auto learns from it. Auto runs on your Mac and keeps counts of words, never your text.

### Make your own

1. Choose **+** beside **Filters** in the sidebar.
2. Describe how it should write, or choose **Add sample…**, then choose **Draft**. Or choose **Write manually**.
3. Check the draft, try a sentence with **Try**, and choose **Save filter**.

On a saved filter's page:

- **Rules** is a plain-text list, one rule per line. Change it and choose **Save**. Built-in filters have one too.
- **Auto conditions** holds the apps, window titles and words that pick this filter.
- **Paste style** sets a font, size, color, bold and italic for Google Docs and Slides in Chrome or Safari, Word, PowerPoint and Pages. **Use Copied Style** reads them from an answer you copied. Pages styles only an empty line, PowerPoint uses the slide's own font, size and color, and other apps get plain text.
- **Write quantities as digits**, under **More** (⋯) → **Edit…**, turns "fifteen percent" into 15%.

Your coding agent can make a filter from your finished work too: ask it to follow [AGENT_FILTERS.md](AGENT_FILTERS.md).

## Teach a filter

1. Open **Learn** in the sidebar. Paste text you finished, or drop PDF, Word, RTF, OpenDocument, Markdown or plain text files.
2. Pick the filter next to **For** and choose **Suggest rules**. The first time, WorkFlow asks before sending writing to a provider that isn't on your Mac.
3. Choose **Keep** to add a rule to the filter, or **Skip** to drop it.

The provider gets the filter's rules and the first 20,000 characters of each document. WorkFlow keeps the rules and word counts for Auto, not your writing. No model is trained.

**Small fixes.** Turn on **Learn from what you change after a paste** in **Settings → Dictation**, and WorkFlow rereads the box it pasted into for up to 10 minutes. It keeps your version of that dictation in History, and repeats small fixes you make often, such as a name's spelling. This uses no AI and sends nothing. In apps such as Slack, Claude and ChatGPT it turns on their Accessibility support, which can use more memory until that app quits. Learn lists each fix with **Undo**. It can't read Mail's message window, or Google Docs in the Loon browser.

### Use your own AI

**Set up with your AI**, at the top of **Learn**, lets any AI you already use, such as ChatGPT or Claude, suggest filters and rules. WorkFlow sends nothing itself.

1. Untick any app or filter your AI may not see. WorkFlow remembers it.
2. Choose **Copy prompt** and send the text to your AI. The box shows all of it: your filters with their rules and apps, and up to 200 of your newest changed dictations, if **Learn from what you change after a paste** is on. Without any, your AI asks you up to five questions instead.
3. Copy its answer and choose **Paste answer**. Each change, eight at most, shows before and after, and waits for **Keep**. **Undo** puts it back, and a refused one says why. A removed filter waits under **Removed**, where **Bring back** returns it whole.

Never in the text: audio, password fields, window titles, the rest of the text box, any dictation that looks like it holds a key, and 1 in 4 of your changes, kept back to score rules later. WorkFlow can't recognize every secret, so read the text before you send it.

## Words

Add names and terms WorkFlow gets wrong to **Words** in the sidebar: **Heard as** is what it wrote, **Write as** is the right spelling. Two switches there are off by default:

- **Help Parakeet hear these words** also checks the audio for them, with a second 98 MB model.
- **Look up new names** sends a name WorkFlow doesn't know, with its sentence, to Claude for a web search and adds the spelling to Words. It needs a Claude key and costs about $0.01 a name, at most 100 names a month.

## Meetings

Open **Meetings**, name the meeting, and choose **Start meeting**. Choose **Stop and save** to end it. WorkFlow transcribes it on your Mac and doesn't paste it or send it for cleanup.

You can keep dictating during a meeting; the recording hears that too. A meeting keeps recording when the screen locks, and ends by itself after 60 minutes without speech. Quitting WorkFlow asks first and saves what was recorded.

## History

**History** lists every dictation, newest first, with search at the top. Select one to see **Written** and **Heard**, the filter and why it was used, and the time saved.

- **Copy** copies the text. **Regenerate With** transcribes the recording again, with the same filter or another.
- **Original kept** marks a dictation that cleanup couldn't finish. **Cost stop** marks one where the monthly stop had paused it.
- **Delete Recording** deletes the words and the audio.
- Drop an audio file on the window to transcribe it.

If WorkFlow closes before a recording is transcribed, it comes back at the next launch as "Recovered recording". Choose **Regenerate Transcript** on its row to transcribe it. A recovered meeting counts as a dictation, so its text then goes for cleanup.

## Settings

Open it from the sidebar or with ⌘,.

- **Shortcut:** the key that starts dictation, and a second one if you want it.
- **Dictation:** language, pasting, the clipboard, learning from your changes, and ignoring Esc.
- **Recording capsule:** its color.
- **Startup:** launch at login, and start without the main window.
- **AI:** cleanup on or off, your provider, and the monthly stop.
- **Storage:** space used, deleting old recordings, and removing unused speech models. Transcribed recordings are compressed to about a fifth of their size, which can't be undone.
- **This month:** time saved against typing at 40 words a minute, and how it's calculated.

## Set up AI cleanup

Dictation works without it. Open **Settings → AI** and pick a **Provider**:

| Provider | What you need |
|---|---|
| **ChatGPT plan** | Choose **Continue with ChatGPT** and sign in, then **Test**. Go, Plus, Pro and Business work; on Business an admin must allow WorkFlow. |
| **Claude plan credits** | Max, Ultra or Team. On claude.ai, under Settings → Billing (Team owners: Organization settings → Billing) → API credits, link an organization, then create a key in it in the [Claude Console](https://platform.claude.com/settings/keys). |
| **Anthropic** | A key from the [Claude Console](https://platform.claude.com/settings/keys). |
| **OpenAI** | A key from the [OpenAI dashboard](https://platform.openai.com/api-keys). |
| **Amazon Bedrock** | A key from the [Bedrock console](https://console.aws.amazon.com/bedrock/home#/api-keys) that can use Nova Micro in `us-east-1`. |
| **Azure OpenAI** | Your resource's endpoint, deployment name and key. |
| **Ollama** | [Ollama](https://ollama.com) running on your Mac. No key. |
| **OpenAI-compatible** | The service's base URL, model ID and key. |

Paste a key into the secure field and choose **Save & Test**. It is saved in macOS Keychain only if the test succeeds.

WorkFlow recommends Claude Haiku 5.5, which the two Claude providers use. It joins sentences split by a pause better than Nova Micro, costs three to four times as much, and is slower on long dictations.

## What it costs

WorkFlow is free, and transcription on your Mac has no fees. Only AI cleanup, **Draft**, **Try**, **Learn**, **Look up new names** and connection tests can cost money, billed by your provider. Ollama is free.

**Thirty days nonstop.** This assumes 150 words a minute, day and night, on Nova Micro at [AWS's US East price](https://aws.amazon.com/bedrock/pricing/) from October 1, 2026: $0.035 per million input tokens and $0.14 per million output tokens.

- **Words:** 30 × 24 × 60 × 150 = 6.48 million, about 8.6 million tokens.
- **Output:** about the same 8.6 million tokens, $1.21.
- **Input:** the same 8.6 million tokens, $0.30, plus 410 to 555 tokens of instructions with each request.
- **Total:** $2.54-$2.90 for long recordings (about 71,700 requests), or $2.75-$3.19 for one-minute dictations (86,400 requests).

**One real month.** In September 2026 the maintainer's 253 cleanups, from about 2.8 hours of recording, came to an estimated $0.0048. The instructions have grown since, so 100 such cleanups a day would now cost about $0.07-$0.08 a month.

**The monthly stop.** When WorkFlow's estimate reaches $0.25, Bedrock requests pause until next month and dictations keep their original words. Change the amount or turn it off in **Settings → AI**. It covers only Amazon Bedrock, and it's an estimate, not a billing cap; set a spend limit with any other pay-per-use provider.

**Plans.** ChatGPT cleanup uses [your plan's allowance](https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites). Claude Max, Ultra and Team include [monthly API credits](https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans). When either runs out, dictations keep their original words, unless your Claude organization has purchased credits, which it then bills.

## If something doesn't work

- **The shortcut does nothing:** check that WorkFlow is in the menu bar. For `Fn` or another single key, allow Input Monitoring.
- **`Fn` also opens emoji or macOS Dictation:** in System Settings → Keyboard, set **Press 🌐 key to** to **Do Nothing**.
- **Text is copied but not pasted:** allow Accessibility again, or press ⌘V.
