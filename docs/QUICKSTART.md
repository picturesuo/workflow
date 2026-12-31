# WorkFlow quickstart

## Install

### With Homebrew

On an Apple Silicon Mac with macOS 14 or newer:

```bash
brew install --cask picturesuo/tap/workflow
open -a WorkFlow
```

Updates: `brew upgrade`. Permissions you grant carry over to new versions.

WorkFlow's releases are signed with WorkFlow's own certificate but are not notarized by Apple, which needs a paid Apple Developer Program membership. The Homebrew cask removes macOS's download mark, so WorkFlow opens without a warning.

### Download without Homebrew

1. Download `WorkFlow-VERSION-macOS-arm64.zip` from [WorkFlow Releases](https://github.com/picturesuo/WorkFlow/releases/latest), open it, and drag WorkFlow to Applications.
2. Open WorkFlow. macOS says Apple could not verify it; choose **Done**.
3. Open Apple menu → System Settings → Privacy & Security.
4. Scroll to Security and choose **Open Anyway** next to WorkFlow.
5. Choose **Open Anyway** again and enter your login password.

Repeat steps 2 to 5 for each new version. Permissions you grant carry over. When WorkFlow later ships notarized builds, they open without these steps, and you grant Microphone, Accessibility, and Input Monitoring once more.

### Local source build

On an Apple Silicon Mac with macOS 14 or newer:

```bash
git clone https://github.com/picturesuo/WorkFlow.git
cd WorkFlow
./Scripts/install-local.sh
open /Applications/WorkFlow.app
```

The first build downloads dependencies and can take several minutes. WorkFlow now uses its own `com.picturesuo.WorkFlow` identity. When upgrading from Chat or GlowScribe, it copies preferences and History/models forward once, without deleting the old data, and moves provider credentials into WorkFlow's Keychain identity. An interrupted copy goes on at the next launch. The old folders stay until you remove them under **Settings → Storage**. macOS privacy grants cannot be copied, so approve WorkFlow once under Microphone, Accessibility, and, if selected, Input Monitoring. On macOS 26 or newer, the installer can reuse the exact trusted signer from a working installation. Otherwise, if it reports that no Apple-issued signing identity exists:

1. Open Xcode → Settings → Accounts.
2. Add an Apple Account and select **Manage Certificates**.
3. Create an **Apple Development** certificate.
4. Run `./Scripts/install-local.sh` again.

An agent can handle the terminal steps, but the user should complete Apple-account dialogs and enter API keys personally. See [AGENT_SETUP.md](AGENT_SETUP.md).

## Grant permissions

When WorkFlow opens, allow:

1. **Microphone**: records speech locally.
2. **Accessibility**: pastes into the app that was focused when recording began, and, under Auto with a Use in rule that names title words, reads that app's window title as recording begins. While secure typing is on, as it is in a password field, a dictation's start also reads what kind of field has focus in that app. With **Learn from what you change after a paste** on, it also rereads the text box a dictation was pasted into, for up to 10 minutes.
3. **Input Monitoring**: needed only when you choose `Fn`/globe or another single-modifier shortcut.

While Microphone or Accessibility is off, a notice at the top of the window says so; press **Enable** there, or open System Settings → Privacy & Security. Pressing record or **Start meeting** in the window without Microphone asks for it instead of recording silence. WorkFlow detects a newly granted Input Monitoring permission and activates the selected shortcut automatically.

## Settings at a glance

Settings is one page of the main window. Open it from the sidebar, with ⌘, or from the menu bar. Filters, vocabulary, and learning have pages of their own.

- **Shortcut**: the key that starts dictation, and an optional second key. Hold it to talk; a quick tap keeps listening until the next tap. Pick **Key combination** to use one instead.
- **Dictation**: the language, whether text is pasted where you're typing and kept on the clipboard, whether WorkFlow keeps what you change after a paste, and whether Esc is ignored while recording.
- **Recording capsule**: its color, with a sample.
- **Startup**: whether WorkFlow launches at login and opens without the main window.
- **AI**: AI cleanup on or off, the provider that runs cleanup, Draft on the New filter page, and Learn, that provider's own fields, and the monthly estimated-cost stop. A key you typed stays in its field while the window is open, also when you visit another page, and is saved only by **Save & Test**.
- **Storage**: how much space recordings use and their folder, when old recordings are deleted, speech models no longer in use, and, while they exist, the folders of earlier versions (Chat and GlowScribe).
- **This month**: the time saved by speaking, and how it's calculated.

## Main window at a glance

- **Sidebar**: **History** and **Meetings**, each with its count; **Filters**, which opens every filter as a card, with **+** for a new one; each filter under it with its icon (**Auto**, **Everyday**, **Technical**, **Homework**, **Writing**, and saved filters with the icon you picked, or their base filter's); **Words** and **Learn**; this month's time saved; and Settings. The sidebar hides when the window is narrower than 700 points; **More** then lists **Filters**, **Words**, and **Learn**, with the count of finished files waiting on Learn.
- **Toolbar**: the page's name (and a list's count), search on History and Meetings, the filter chip, the record button, **More** (⋯) for **Start Meeting Recording…**, **Microphone**, Settings, and **Delete All Recordings…**, and a button that shows or hides the inspector. The filter chip shows the current filter's icon and name and chooses the filter for the next dictation; its **Manage Filters…** opens the Filters overview. The record button's menu (⌄) chooses the microphone. While it listens, the button shows a small vermilion stop square, a faint halo that follows your microphone's level (a still halo means the microphone hears nothing), and a timer beside it. While a meeting records, the record button stops and saves it. When the sidebar is hidden, **More** and its Learn item show how many finished files are waiting to be learned from.
- **Meetings**: a **Start meeting** button at the top, beside the meeting's name, which starts as today's date and time and can be edited. One click (or Return in the name field) starts recording; nothing pastes. While the meeting records, the top shows its clock and **Stop and save**. Your dictation shortcut keeps working while a meeting records, and a meeting can start while you dictate; stopping one leaves the other recording. After a meeting stops, it is transcribed in the background: the shortcut still records, and a dictation you stop then is transcribed and pasted right away, while the meeting's row in History is still being transcribed. The same holds while an imported file is transcribed or a row is regenerated. What you dictate during a meeting is in the meeting's recording too, since both hear the same microphone. **Start Meeting Recording…** in **More** and in the menu bar opens Meetings with the name field ready; while a meeting records, the menu bar item stops and saves it.
- **History**: dictations grouped by day, newest first. Each row shows the icon of the app the text went to, up to three lines of what was written, the time, and a chip with the filter's symbol and name (none for Everyday picked by hand). A warning chip marks a dictation where cleanup kept the original words or this month's cost stop paused it, and a **Short · AI skipped** chip a dictation of 8 words or fewer, which skips AI cleanup; **Regenerate** sends it for cleanup. While you dictate from this window, the first row says **Listening**, then **Transcribing…**, then becomes the finished dictation. Hover or select a row for **Copy** and the ⋯ menu, or right-click it, for Play Recording, Regenerate Transcript, Regenerate With, and Delete Recording. The arrow keys move the selection. When no inspector shows, a row longer than three lines offers **Show full text**, and **Show less** folds it again; search matches stay marked either way. A failed transcription that kept its audio shows **Regenerate** in place of Copy. A recording WorkFlow closed on before transcribing it (a quit, crash, force quit, restart, or power cut), or one History could not save, comes back at the next launch as a failed row marked "Recovered recording"; nothing is transcribed or pasted until you choose **Regenerate**, and you can delete it like any other row. If History's own file can't open, a notice at the top says why; new dictations are saved and join it once **Try Again** works, and **Start Fresh…** keeps the old file under a new name and starts an empty History; **Delete All Recordings…** deletes that file and its audio too.
- **Regenerate**: while AI cleanup is off, Regenerate Transcript sends nothing of a dictation, and the dictation keeps its filter for the next Regenerate with cleanup on. A filter picked under Regenerate With still sends the text to the provider named in that menu. A meeting's text is not sent for AI cleanup, unless WorkFlow had to recover the meeting after a quit, a crash or a failed save, which makes it a dictation in History. A regenerate that fails, finds no audio, hears no speech or fails at cleanup leaves the row as it was, and a notice at the top of the window says why.
- **Inspector**: the selected dictation in full. **Written** shows the text with the words cleanup changed marked; **Heard** shows what the recognizer heard. Below are the app, the filter and why it was used, the learned preferences applied, how cleanup ran, the time saved, and the audio, with **Copy**, **Copy Heard**, **Regenerate With**, and **Delete**. Dictations from before WorkFlow kept the heard text say so. Drag its left edge to make it 240 to 420 points wide, or drag it toward the right edge to put it away; bring it back with the toolbar button, **View → Show Inspector** (⌥⌘I), or a drag from the window's right edge. WorkFlow remembers its width and whether it shows. The inspector hides when the window is narrower than 760 points.
- **Deleting and importing**: **Delete Recording** and the inspector's **Delete** ask first. Drop audio files on the window to transcribe them: each is copied into History first, so you can move or delete the original, and a file that can't be imported gets a notice that says why.

## First dictation

1. In onboarding, keep the permission-free `Option`+backtick shortcut or choose `Fn`/globe and enable Input Monitoring.
2. Download the recommended Parakeet v3 model (about 483 MB). Onboarding shows its percentage and marks it **Ready** when complete.
3. Choose **Homework**, **Technical**, **Everyday**, or a saved custom filter with the filter chip in the main window's toolbar or in WorkFlow's menu-bar menu.
4. Put the cursor in any text field, hold your chosen shortcut, speak, and release it.
5. Keep the cursor in the intended field until text appears. WorkFlow targets the app that was active when recording began, but changing fields inside that app can redirect the paste.

While you speak, a small capsule near the top of the screen shows a dot, a thin waveform, and the clock. Drag it anywhere and later dictations appear there too; double-click it and the next dictation appears at the top again. Dragging it doesn't stop the recording or take focus from your app.

With `Fn` or another single modifier as the shortcut, pressing another key or clicking in the first second of the press cancels the recording, so shortcuts such as `Control`+`C` still work. After that, clicks and keys other than Escape leave the recording running.

To color the capsule, open **Settings → Recording capsule** and pick a **Color**: one of the Mac's accent colors, **Follow macOS accent**, or **Custom** for any color from the Mac's color picker. **Color the** chooses whether the waveform takes the color or the whole capsule does; the sample below shows the result. WorkFlow keeps the color's hue and sets its lightness so the capsule stays readable, which draws a pale pick darker. **Default** keeps the standard capsule, and with Increase Contrast on the capsule always uses it.

With Parakeet, a long dictation is recognized while you speak. WorkFlow cuts it at pauses into pieces of up to about 14 seconds and recognizes each one as soon as it's complete, so when you release the shortcut only the last piece is left, however long you talked. The words are the same as recognizing the whole recording afterward, and if the saved recording is another file, or another length, than the one WorkFlow followed, it recognizes the saved file instead.

Use Homework for developed prose, Technical for compact commands sent to computers or coding agents, and Everyday for natural messages.

The main window shows this month's time saved and how many times faster than typing, for example **≈12 min saved · 3.1× faster**. It opens **This month** in Settings, where **How it's calculated** has the details:

- **Active speech** is the time the speech detector on your Mac heard you talking. Pauses, thinking, reading, and waiting for the text aren't counted. It's an estimate: other voices or a steady hum can count as speech, and whispers can be missed.
- **Time saved** is the estimated time to type the words you said, as the recognizer heard them before cleanup, at an assumed typing speed of 40 words a minute, minus active speech. Cleanup that writes more than you said doesn't raise it. **× faster** is that typing time divided by active speech. Both can show that speaking was slower. Editing afterward isn't measured, and the typing speed is an assumption, not a measurement.
- Totals add words and seconds across dictations before dividing. Dictations from before WorkFlow measured active speech, meetings, imported audio, failures, and items still processing are listed as not counted, and a regenerated dictation keeps its first figures.

History labels each comparable dictation with its own time saved and × faster. The estimated cost of cleanup this month is under **Settings → AI**, beside **Monthly stop**.

To make a mode more specific, choose **+** beside **Filters** in the sidebar, pick what it builds on, and describe the change in plain language, for example "Use more hyphens." Turn on **Write quantities as digits** if you want numbers as digits. The filter appears next to the built-in modes right away, and the next dictation uses it once you pick it.

Cleanup never answers what you dictate: a question or request comes back rewritten as that question or request, or as your original transcript.

WorkFlow launches at login and stays available in the menu bar by default. Dictation works entirely locally before any API is configured.

WorkFlow doesn't record in a password field: the capsule says **Password field, not recorded**, and you type the password. With `Option`+backtick nothing is recorded there either, but the press may not reach WorkFlow: then no message shows, and it can type a character into the field. The check works where the app tells macOS that the field holds a password, as Safari and Chrome do; a password prompt inside Terminal doesn't.

Escape cancels a dictation. Once a recording has run for 10 seconds, the first Escape only asks you to confirm, and a second Escape within 5 seconds cancels; after those 5 seconds the next Escape asks again, even if WorkFlow was briefly too busy to clear the prompt. Escape works the same while you hold the shortcut. If the shortcut includes both Option and Command, macOS may take that Escape to force quit an app instead.

If you sometimes press Escape accidentally, turn on **Settings → Dictation → Ignore Esc while recording**. Escape will then leave active dictations recording; use the configured recording shortcut to finish normally. Escape while a stopped dictation is still transcribing cancels its paste either way: the words stay in History as they were heard, and nothing is sent to your AI provider.

### A microphone button in another app

One other app can have a button that starts and stops WorkFlow. The capsule shows as usual, and the shortcut and Escape work on that dictation too. Its words are pasted as spoken, with your Vocabulary spellings but no AI cleanup, even if pasting is off in Settings. For whoever builds the button:

- Post the distributed notification `com.picturesuo.WorkFlow.dictation.request` with `start`, `stop` or `cancel` as its `object` string and no `userInfo`.
- Listen for `com.picturesuo.WorkFlow.dictation.state`, whose `object` is `listening` once the microphone is on, `done` once the dictation is over, or `unavailable` if it could not start or a password field has focus. The words can arrive a moment after `done`, or not at all if the paste failed. Cancel during transcription pastes nothing but keeps the text in History.
- WorkFlow obeys only the app in `MicrophoneRequestCore.allowedApp`, and only while it is in front. Otherwise, or if WorkFlow isn't running, there is no answer.

## Custom filters

Make cleanup write the way a class, job, or app wants:

1. Choose **New filter** on the **Filters** overview, or **+** beside **Filters** in the sidebar.
2. Describe how it should write, or choose **Add sample…** for writing that shows the style (a document, an email, your notes), then choose **Draft**. Or choose **Write manually** and write the instructions yourself. If a draft fails or you press **Stop**, your words stay in the box.
3. Review the draft's name, the filter it builds on, and its rules; **Edit** changes any of them. **Try** runs one sentence through the draft without saving anything or adding to History; it counts toward the monthly cost stop like any other AI request. Then choose **Save filter**.
4. Choose **Use** on its page or pick it with the filter chip in the toolbar. The next dictation uses it; one of 8 words or fewer gets only its digits, without AI. No restart needed. Edits apply to the next dictation too. Saving a filter never changes the one in use or turns **Auto** off. Leaving a filter page with unsaved work asks first.

A couple of ideas:

> Join closely related sentences with semicolons.

> Capitalize product names and hyphenate compound modifiers.

Each filter builds on a built-in mode: **Everyday** (light cleanup in your voice), **Technical** (compact instructions for coding agents), **Homework** (complete explanations, numbers as digits), or **Writing** (your own voice for essays, long sentences and semicolons kept). Saved filters show up next to those modes in the main window's filter chip and sidebar and the menu bar's **Filter** menu.

Each filter has a page in the main window: the written result (expand **Example** for what it heard), expandable **Rules** with a box to add one, **Teach from file** (below), and, for a saved filter, **Auto conditions**. The safety rules WorkFlow always adds, and what it learned from your writing, are folded under the rules. A rule you type in the box, such as "Never use em dashes", is listed under **You added** and goes with every cleanup that filter does, and only that filter, built-in or saved, whether or not learning is on; its × removes it. A filter keeps 20 typed rules. A saved filter's page edits it in place, and **More** (⋯) edits its name, icon and base, deletes it, or makes a new filter from it: a copy to change and save, with its rules and paste style but not its Auto conditions, since Auto words and apps pick one filter. Three starters ship with the app: Everyday with digits, Everyday with words, and More hyphens.

A saved filter's page also has **Paste style**: switch it on and that filter's dictations paste in the font, size, color, bold and italic you set there, such as Georgia 12 pt bold dark red for answers in a class document. A font or size left empty is the app's choice. **Use Copied Style** fills them in from an answer you already formatted: copy it in Google Docs or Word first. Styled text goes only to Google Docs and Slides in Chrome or Safari, Word, PowerPoint and Pages; every other app still gets plain text. Two of them follow their own paste rules: Pages keeps the style on an empty line and gives a line that already has text that text's style, and PowerPoint keeps the bold but uses the slide's own font, size and color. When WorkFlow puts back your earlier clipboard after pasting, it restores every format it held.

**Auto** can pick the filter for you. Give a filter a few Auto words or a Use in app on its page, then choose **Auto** with the filter chip, or turn on **Choose automatically** on the **Auto** page. Expand **How Auto chooses** to see what Auto listens for. A filter's **Auto conditions** card lists its Auto words and the apps where Auto uses it, each optionally with words the focused window title must have: Google Chrome with "HW" picks it in a Google Docs window titled "Bio HW 4 - Google Docs" but not in "Bio Notes - Google Docs". The words must appear whole, so "HW" does not match "Schwartz". When a dictation goes to such an app and window, Auto uses that filter before anything else; a rule with title words beats an app-only rule, and two filters that fit equally well fall through to the next checks. If **Recognize math and science** (below) sends a dictation to your math filter, Auto uses that filter. Otherwise, when at least two of a filter's phrases come up in one dictation and no other filter also has two, Auto uses that filter; one phrase, a tie, or none falls back to the filter you set under **When unsure**, which is Everyday until you change it. Auto uses the built-in Homework filter only when you set it there or as the math filter; otherwise choose it yourself. Auto is deterministic and runs on your Mac: no extra request and no model. Besides the words, it reads only the app in front as you start and, when a filter has a Use in rule with title words, that window's title, through the Accessibility access WorkFlow already has for pasting. The title stays in memory for that dictation; History records the rule that matched, such as "Auto: used in Google Chrome, title has HW", never the title. Picking a mode or filter by hand turns Auto off again, and History shows which filter Auto chose. The **Auto** page's **Try a sentence** lets you pick a Use in app and type a window title to see which filter Auto would pick.

Under **Math settings**, **Recognize math and science** (on by default) also listens for spoken operations such as "equals", "squared" and "divided by" and for subject words such as "velocity" or "moles", against everyday cues such as money, clock times, days and errands. When math clearly wins, Auto uses the filter under **Math filter**: the **Math & science** starter or any mode or filter you pick. The starter is saved to your filters, where you can edit it, when you turn on Auto or Recognize math and science or pick it; if a filter already has its name or your list is full, Auto uses its built-in wording instead. While it is on and its filter is available, the math check runs right after Use in rules, and a filter's trigger phrases pick it only when no Use in rule fits and a dictation does not clearly sound like math. If the filter you picked for math is deleted, Auto stops switching for math until you pick another; until then, and whenever Recognize math and science is off, Use in rules and then phrases decide. **How sure before switching** sets how clear the win must be (Careful, Balanced or Eager), **Write every quantity as digits in math** turns "three x" into "3 x" as well as larger numbers, and **More subject words** and **Words that mean everyday** add your own words to either side. History then reads, for example, "Math & science · Auto: sounds like math: equals, squared".

Filters are instructions for the model, not guarantees. WorkFlow checks the numbers in the output against what you said, and if they don't match or cleanup fails, you get your original transcript. Filters need AI cleanup turned on, and a dictation of 8 words or fewer skips them, except for writing quantities as digits, which runs on your Mac.

Digits don't depend on the model. Built-in Homework, and any filter with **Write quantities as digits** turned on, has WorkFlow write plain spoken quantities as digits itself after a successful cleanup, or in place of cleanup for a dictation of 8 words or fewer, so "fifteen percent", "twenty twenty six", and "one hundred five" become 15%, 2026, and 105. The same number check runs on the result. Zero to nine on their own keep their words, except in a dictation Auto sent to the math filter with **Write every quantity as digits in math** on. Ordinals, times, codes and phone numbers, numbers in quotes, names, and titles, decades, amounts such as "a few hundred" or "ten to twenty thousand", ranges that could be read two ways such as "between one hundred and fifty thousand", and other back-to-back numbers always keep their words. If cleanup fails, you still get your original transcript. Writing "digits" in a filter's instructions only asks the model; the checkbox is what turns this on.

On the New filter page, nothing leaves your Mac until you press **Draft**. You can drop or add an essay or problem set you already finished as a sample file; a long file is cut to its first 4,000 characters, and only the name, icon, base mode, digits choice, Auto words, and instructions are saved, never the example. The icon is suggested on your Mac from the filter's name and instructions; pick any other.

### Train a filter from finished work

Each filter's page has one **Teach from file** card. Expand it and choose **Choose file…** or drop several files at once: PDF, Word, OpenDocument, RTF, Markdown, or plain text, typed or dictated. For each file WorkFlow runs Learn's matching for that filter only, so the dictations made with it teach it and the rest wait for **Learn**. It also sends the file's first 20,000 characters, in parts of up to 4,000, to your cleanup provider, which proposes up to five style rules per part.

Before a file first goes to a provider that isn't on your Mac, the card asks, as **Learn** does. **Send and propose rules** remembers your yes for that provider, and for Ollama or an OpenAI-compatible server, for that server address only; **Ask Before Sending** at the bottom of the card takes it back. **Only match my dictations** sends no file text this time, and **Cancel** imports nothing. If you switch providers during an import, files after the switch go to the new provider only once you say yes to it; until then they only match your dictations. Imports run one at a time, so while one filter trains or waits for your answer, the other filters' cards say which filter and offer **Cancel**. Suggested rules change nothing until you **Keep** them; **Skip** drops one. Kept rules, up to 20 per filter, join the filter's **Rules** and go with each cleanup while learning is on. Each file is listed with what it taught, and **Remove** takes back its rules and what its dictations taught. A filter keeps its 40 newest files; importing another removes the oldest the same way and says which. WorkFlow keeps each file's name, counts, and rules, never its text.

## Learn from finished writing

**Learn** in the main window's sidebar is one box: drop a file on it, choose **Choose file…**, or paste text you finished. PDF, Word, RTF, OpenDocument, Markdown, and plain text work; a file is read on your Mac, shown by name and word count, and its first 100,000 characters are used. Pick a filter next to **For**, check the provider and model, then press **Suggest rules**.

For a remote provider, **Match only** shares just the short edits WorkFlow matches to that filter's dictations, with a few nearby words. **Send** also shares current rules and up to the first 20,000 characters of your writing in parts. WorkFlow remembers **Send** for this provider (and, for a configurable server, this address) until you choose **Ask Before Sending**. **Cancel** leaves the writing in place without sending it. Local models run on this Mac.

The suggestions come back on Learn under **Suggested for** the filter, each with **Keep** or **Skip**; kept rules join that filter's **Rules**. The **Learning** switch at the top turns learning off and back on; off stops using what was learned and deletes nothing. Pasted text is listed on the filter's page as "Pasted text" with the time.

From the matched dictations WorkFlow keeps small style preferences it can check against your edits: spacing, hyphenation, and capitalization, fillers such as "um" or "basically", semicolon joins, digits, and contractions. A saved filter keeps its own list, and its saved instructions never change. Edits that change a value or a negation are left out, and so is a word swapped for another, such as "lunch" → "launch" or a respelled name: you can add one to Words yourself, but it is never learned on its own. These checks can't catch every change of meaning, so look over what was learned.

It can only match dictations that are still in History, and History saved before WorkFlow kept the original transcript is compared by its final text only.

### What you change after a paste

Turn on **Settings → Dictation → Learn from what you change after a paste** and WorkFlow keeps your version of each pasted dictation. After a paste it rereads that text box as you change it, and once more when you click away, switch apps or start the next dictation, for up to 10 minutes. It follows the dictation's place in the box as you edit, so a two-word reply you retype completely still counts, and keeps only that passage with what you type inside it: text that was already in the box, and anything you type before or after it, are left out. When you change the dictation's end and keep typing, it keeps only the first sentence or line you type from there, where macOS's sentence splitting says a new sentence starts; it can start one after an abbreviation such as "p.m.". A chat box that empties when you send keeps the message as it was sent; Select All then Delete looks the same as sending, so a message cleared that way keeps what it said before. Pasting over most of the dictation, or an app filling the box in its place, ends the watch with what the box said before. A box left empty, one too long to read (over 100,000 characters), an edit that runs from the dictation into the text around it and adds words, or a message sent or replaced right after a change WorkFlow could not read keeps nothing. The kept text is saved with the dictation in History on your Mac, beside the text WorkFlow pasted and the filter it used, and **Delete Recording** deletes all three. Password fields are never read, and nothing is sent. Mail's message window shows its text to macOS only in parts WorkFlow does not read yet, so a dictation pasted into an email keeps nothing; for documents, bring the finished file to **Learn** instead. To read the boxes of apps built on Electron, such as Slack and the Claude and ChatGPT apps, WorkFlow turns on their Accessibility support, which stays on until that app quits and can make it use more memory.

From what you kept, WorkFlow learns the small fixes you repeat and makes them for you in the final text after cleanup, by plain replacement, so no AI is involved and nothing is sent. It compares the pasted and kept text word by word and counts the dictations where you made the same fix. A word macOS's spelling dictionary doesn't know, such as a name, or a spelling joined into one word ("Flexi loop" to "FlexiLoop") is learned after you fix it once; a look-alike name or a capital after 2; another word, a word you delete, contractions, punctuation, the comma before "and" in a list, and number style with the value unchanged (3 PM to 3:00 pm) after 3. Each needs you to make the fix in at least 80% of the places it could apply; when it doesn't, WorkFlow tries the same fix in one filter only, then tied to a word beside it. A change to a number, day, time, month or yes or no, a typing slip, an 's added or dropped alone, a sign-off, words you add, more than 3 words, or a sentence you mostly rewrote is never learned. A greeting you change, such as Hi to Dear, is learned only for the filter you changed it in. **Learn** lists the newest fixes in plain words, with how many dictations each was seen in, by you or made by WorkFlow, a short before and after, and **Undo**, and counts the repeat fixes it made for you; **Show all** lists the rest. Changing a fix back twice turns it off, and **Remove** clears it from the list; **Undo** removes a fix. Neither comes back by itself. A fix stays until you undo it: deleting the dictation it was learned from deletes only its before and after.

Google Docs, tried in the Loon browser, shows macOS none of a document's text, so a dictation pasted into a Google Doc keeps nothing either; bring the finished file to **Learn** instead. Google Docs in other browsers is not tried yet.

### A watched folder

Instead of dropping each document, open **Watched folder** at the bottom of Learn, choose one folder, and save finished work there. Unlike the box above, the folder teaches every filter: each matched dictation teaches the mode or filter it was made with, and older History with no recorded mode teaches the filter in use. WorkFlow notices new or changed files while it runs and checks them on your Mac against all of History, not only the newest 5,000, then shows a count on **Learn** in the sidebar, or on **More** and its Learn item when the sidebar is hidden. Checking sends nothing. One **Learn** teaches from every waiting file; when two files hold the same dictation, the newer file's edits are the ones learned. Choose **Automatically** under **Learn from matches** to skip the click: Learn then runs once the folder has been quiet for 30 seconds. A file saved again with the same words is not offered again. For each checked file WorkFlow keeps only its name, date, size and a short digest, never its text.

With **Suggest Auto words from finished work** on, words that a saved filter's matched dictations use far more than the rest of History are suggested on that filter's page. **Add** puts one in its Auto words; **Dismiss** hides it for good. Nothing is added without a press.

This is preference learning, not model training: no model is retrained. Preferences apply automatically to their mode or filter, and each filter's page lists what it learned, to switch off or delete; Regenerate never brings back one you removed.

## Questions stay questions

Cleanup rewrites what you said. It doesn't answer it. A question you dictate comes back as that question, and a request, even one aimed at an AI or one that says to ignore the rules, comes back as that request. That rule sits above every mode and custom filter, and the transcript goes to the provider marked as text to rewrite.

If the reply drops a question you asked, or is made of material you didn't say, like an answer, advice, a poem, or a joke, WorkFlow uses your original transcript. A missing question mark alone is fine. These checks catch clear answers, not every subtle change of meaning.

Cleanup removes standalone "um", "uh", "er" and "hmm" in every filter. WorkFlow deletes any the model leaves, and does the same to the original transcript when cleanup fails, the cost stop is reached, or a dictation of 8 words or fewer skips cleanup. "Uh-huh", "uh oh", "mm-hmm" and an "um" in quotes stay, and so does everything when cleanup is off. This runs for English only, since "um" and "er" are words in other languages.

When you restart by saying the same words again, as in "I can't, I can't make it" or "what's the, um, what's the status", cleanup may keep just one take. The question or negation in it still has to come through, and a reply that drops it gets your original transcript. A percent or a minus you say twice, as in "5%, 5%, and 10%" or "ten minus two, minus two", has to stay twice, even when you meant a restart.

## Names WorkFlow doesn't know

Add a name to **Words** in the sidebar and WorkFlow writes it your way: **Heard as** is what it wrote by mistake, **Write as** is the right spelling. Adding the same **Heard as** again replaces the old spelling. After you delete a word, **Undo** at the bottom of the page brings it back until you leave Words. If its **Heard as** has a new spelling by then, the old one comes back switched off.

If this version cannot read an entry of Words, your filters or their rules, such as one a newer WorkFlow saved, it keeps the others and sets a copy of the whole list aside before the next change. The list's page says so for as long as the copy exists: **Save…** writes it to a file, **Delete…** removes it.

Turn on **Look up new names** there and WorkFlow finds spellings by itself. After a dictation, each capitalized word that is in neither the dictionary nor Words is sent to Claude with its sentence, never the rest of the dictation, for one web search. When Claude is sure, the spelling is written into that dictation in History and added to Words, so the next dictation has it right. Text already pasted does not change. If a spelling is wrong, fix or delete it in Words; WorkFlow does not look that name up again, unless you choose **Delete All Recordings…**, which also clears its list of names already looked up.

It is off by default. It uses a Claude key, even when another provider does your cleanup. To save one, open **Settings → AI**, pick **Claude plan credits** or **Anthropic** as the **Provider**, and save the key. Then pick your own provider again, because the one picked does your cleanup. Each name costs about $0.01 and is looked up once, at most 100 names a month, about $1.20. It works in English, and never with cleanup off.

## If the microphone stops while you record

When the microphone goes away in the middle of a recording, for example a device is unplugged, a headset disconnects, or the recorder fails, WorkFlow keeps what it recorded until then:

- A dictation ends there, is transcribed and delivered as usual, and the indicator shows **Recording cut short**.
- A meeting is saved to History with the audio so far, and WorkFlow tells you it stopped early.
- When a dictation and a meeting record together, both end and both keep their audio.
- Esc still discards the recording.

A dictation also ends this way, with its words delivered and **Recording cut short** shown, when the Mac goes to sleep, the lid closes, the screen locks or another user takes over, and after 2 minutes in which WorkFlow hears no speech, so a stray quick tap cannot leave the microphone on. A meeting keeps recording through all of these.

While a meeting records, WorkFlow's menu bar icon has a red dot and the running time beside it, in hours and minutes. After 60 minutes in which WorkFlow hears no speech, the meeting ends by itself: everything recorded is saved to History and transcribed, and WorkFlow says why it ended. With headphones on, WorkFlow hears only you, so an hour of listening without a word ends it too.

Quitting WorkFlow while a meeting records asks first. If you end the meeting, what was recorded is saved to History under the meeting's name and transcribed when WorkFlow next opens.

Starting a recording also stops a History recording that is playing, so the microphone doesn't record it.

## Microphones with several inputs

WorkFlow records every input channel of the microphone you pick, and a file you drop in can be stereo or surround. The speech model takes one channel, so WorkFlow mixes the channels that carry sound into one before it transcribes:

- A voice on any single input, such as the second input of an audio interface, is used at its own level.
- Idle inputs more than 40 dB under the loudest one are left out, so they don't thin the voice.
- Several sources, such as a microphone plus call audio on an aggregate device, are averaged.
- Two channels that cancel each other use the louder one alone.

The audio saved in History keeps all of its channels; only what the model hears is mixed. A recording with one channel is read exactly as before.

## Disk space

WorkFlow records as uncompressed WAV, which live recognition and crash recovery read while you speak. Once a recording is transcribed, WorkFlow rewrites its History audio as AAC, about a fifth of the size, with every channel of a mono or stereo recording. What stays WAV: recordings with more than two channels, over 4 GB, unreadable, or too short for AAC to be smaller, and imported files that are already compressed, such as µ-law phone calls, or at a sample rate macOS's AAC encoder doesn't take, such as 88.2 or 96 kHz, or at 11.025 or 12 kHz, where WorkFlow misheard slightly more words in AAC. A recording that is playing, being regenerated, or being copied into the queue is left until it finishes. Playback, Regenerate, and Learn work the same, and no transcript is changed or deleted.

Recording needs 100 MB free. When the disk fills below that, WorkFlow ends the recording, keeps and transcribes what it has, and says the disk is full; a new recording is refused with the same words until there is room.

Older recordings still kept as WAV, from an earlier version, are compressed the same way in the background, oldest first and one at a time, starting a few seconds after WorkFlow launches. There is nothing to press, and the size beside **Recordings** in **Settings → Storage** shrinks as it goes. Each AAC copy is read back in full and must hold as many sample frames as its WAV before the WAV is removed. If WorkFlow quits partway, the next launch removes any half-written copy and carries on with the recordings still kept as WAV. Compressing cannot be undone: AAC is lossy. If you turned compression off in an earlier version, it stays off and your recordings stay WAV. WorkFlow keeps AAC only while Parakeet v3 makes no more word errors on AAC copies than on the originals, which `Scripts/dictation-benchmark` measures.

**Unused speech models**, under **Settings → Storage**, lists each downloaded model other than the one in use, with its size, and **Remove…** deletes them. Whisper models downloaded for an earlier version, which had a Whisper engine, are listed too. A model that is downloading, loading, or recognizing is not listed or removed until it finishes. A model is removed only if it is still unused and still the file that was listed; any model it keeps is named with why. WorkFlow uses Parakeet v3 only and can't download the removed ones again.

## What it costs

There's no WorkFlow subscription, server, or recurring WorkFlow charge. Transcription runs on your Mac, so it has no API fees (electricity and hardware not included). AI cleanup is optional, and provider charges happen only when WorkFlow sends a request to the provider you chose, under your own account: cleaning up a dictation, **Draft** or **Try** on the New filter page, **Learn**, **Teach from file**, or **Save & Test**.

### Thirty days nonstop

The README's headline is a thought experiment: you talk without stopping for 30 days with Amazon Bedrock cleanup on Nova Micro. It uses AWS's US East (N. Virginia) on-demand price of $0.035 per million input tokens and $0.14 per million output tokens, effective October 1, 2026 in AWS's price list published November 2, 2026 ([AWS pricing](https://aws.amazon.com/bedrock/pricing/)).

- **Words:** 30 days × 24 hours × 60 minutes × 150 words a minute is 6.48 million words, about 8.6 million tokens at 1.33 tokens a word.
- **Output:** cleanup about as long as what you said, so about 8.6 million tokens, or $1.21.
- **Input:** the same 8.6 million transcript tokens ($0.30), plus WorkFlow's cleanup instructions with every request: about 410 tokens in Everyday up to 555 in Homework, by WorkFlow's own local token estimate. Nova's count may differ, and custom filters and learned preferences add to it.
- **Requests:** on Nova Micro a dictation goes out in parts of up to 600 characters. Long recordings make about 71,700 requests, for **$2.54-$2.90** in all. One-minute dictations go out in two parts each, 86,400 requests, for **$2.75-$3.19**.

That assumes every request completes. A part whose request times out keeps its original transcript. Homework can write more than you said, which raises the output charge. At this pace the default $0.25 stop pauses Bedrock cleanup after about 2-3 days.

### One real month

In September 2026 the maintainer made about 260 dictations, roughly 2.8 hours of recording. 253 of them went through cleanup with Amazon Nova Micro on Bedrock: 80,712 input and 14,035 output tokens. At the prices above, that's **an estimated $0.0048** for the month, about $0.000019 a cleanup. WorkFlow's cleanup instructions have grown since, so at 100 cleanups like those a day, today's version would come to about $0.07-$0.08 a month.

That's an estimate from the token counts WorkFlow recorded, not an AWS bill, and it's one person's month, not a promise. It leaves out connection tests, requests that failed without a token count, and drafting filters and Learn, which came out in October. Your cost depends on how much you talk, the language, the mode, and the provider; **Settings → AI** shows this month's estimate as you go. AWS billing is authoritative.

### The monthly stop

By default, once WorkFlow's estimate for the month reaches $0.25, Bedrock cleanup, Draft, Learn, and Teach from file pause until next month, and dictations keep their original transcript. You can set the amount from $0.05 to $10 or turn it off. The estimate counts every reply Amazon sends, including one WorkFlow can't use, a **Try** and a connection test, and regenerating or deleting a dictation doesn't lower it. A request that times out brings no token count, so it's left out. The stop covers only Amazon Bedrock with Nova Micro, and it's WorkFlow's estimate, not an AWS billing cap: your AWS bill is authoritative.

### Other providers

Local Ollama cleanup has no per-request fee. OpenAI, Anthropic, Azure OpenAI, and other OpenAI-compatible APIs bill at their own rates, which WorkFlow doesn't estimate and the monthly stop doesn't cover, so set a spend limit with the provider.

### Claude and ChatGPT plans

A plan you already pay for can run cleanup, Draft, Learn, and Teach from file:

- **ChatGPT Go, Plus, Pro, and Business**: in **Settings → AI**, pick **ChatGPT plan** as the **Provider** and choose **Continue with ChatGPT**. Requests count against your plan's allowance for other apps; **Manage usage** in WorkFlow opens [ChatGPT's usage page](https://chatgpt.com/settings/usage). On Business, a workspace admin must allow WorkFlow. OpenAI calls this [using your ChatGPT plan in other apps](https://help.openai.com/en/articles/20001542-using-your-chatgpt-plan-in-other-apps-and-sites), and it's a preview that can change.
- **Claude Max ($100 a month), Ultra ($200), and Team ($20 or $100 per seat, pooled up to $500)** include monthly API credits for one API organization you link to the plan. WorkFlow uses them through a key created in that organization. Free, Pro, and Enterprise aren't eligible, and the credits need at least seven days on the plan. See [Anthropic's terms](https://support.claude.com/en/articles/17154008-monthly-api-credits-for-max-ultra-and-team-plans). Anthropic doesn't let other apps use a Claude.ai sign-in, so a key is the only way in.

ChatGPT Pro and Business also include monthly API credits for a linked API organization ([OpenAI's terms](https://developers.openai.com/api/docs/guides/chatgpt-api-credits)); a key from that organization works with WorkFlow's pay-per-use **OpenAI** provider. Unused API credits expire instead of rolling over. These are Anthropic's and OpenAI's offers and can change, so check the linked pages.

When a ChatGPT plan's allowance runs out, dictations keep their original transcript until it comes back. When Claude plan credits run out, API requests stop until more credits arrive, unless the linked organization has purchased credits, which it then uses and bills. Claude's credits don't cover Claude on Amazon Bedrock, and WorkFlow's cost estimate and monthly stop cover only Amazon Bedrock.

## Use your ChatGPT plan

1. Open WorkFlow → Settings → **AI**, pick **ChatGPT plan** as the **Provider**, and choose **Continue with ChatGPT**.
2. Sign in to ChatGPT in your browser and allow WorkFlow to use your plan. The browser hands the sign-in back to WorkFlow on this Mac; WorkFlow never sees your password and keeps the sign-in in Keychain.
3. Back in WorkFlow, pick a model from the ones your account may use and select **Test**.

If OpenAI says your organization restricts this app, the account belongs to a work or school workspace whose admin must allow WorkFlow; OpenAI doesn't send that answer back to WorkFlow, so WorkFlow only reports that sign-in didn't finish. A personal ChatGPT plan works without an admin.

If the plan's allowance runs out, WorkFlow says so in Settings, keeps your original transcript, and tries again after 15 minutes or when you choose **Try now**. If ChatGPT ends the sign-in, Settings asks you to sign in again. **Disconnect** ends the sign-in with OpenAI and removes it from Keychain.

## Use Claude plan credits

1. On claude.ai, open **Settings → Billing** (Team owners: **Organization settings → Billing**). Under **API credits**, choose **Link organization** and pick or create a Claude Console organization. Only one organization can be linked.
2. In that organization, create a key in the [Claude Console](https://platform.claude.com/settings/keys).
3. Open WorkFlow → Settings → **AI**, choose **Claude plan credits** as the **Provider**, paste the key, and select **Save & Test**. The key is saved to Keychain only after the test succeeds, apart from any pay-per-use Anthropic key.

Cleanup runs on `claude-haiku-5-5`, WorkFlow's recommended model. Credits pay API prices, so a small model also lasts longest.

## Optional Bedrock cleanup

Nova Micro on Bedrock is low-cost and has a monthly stop. WorkFlow recommends Claude Haiku 5.5 instead, through [Claude plan credits](#use-claude-plan-credits) or [an Anthropic key](#optional-openai-or-anthropic-cleanup). On the same dictations it joined more of the sentences a pause had split. It costs roughly three to four times as much per token, is slower on long dictations, and its rewrites were more often refused by WorkFlow's check for changed meaning.

1. Create a scoped key in the [Bedrock API keys console](https://console.aws.amazon.com/bedrock/home#/api-keys).
2. Open WorkFlow → Settings → **AI**.
3. Choose **Amazon Bedrock** as the **Provider** and paste the key into the secure field.
4. Select **Save & Test**. A successful test shows input/output tokens and its estimated cost.
5. Cleanup runs on Nova Micro in `us-east-1` and waits up to three seconds. **Monthly stop** starts at $0.25; pick another amount or **Never**. The stop is WorkFlow's estimate, not a billing cap; when it is reached, Bedrock requests pause until next month and dictations keep their original transcript.

Amazon models are available by default in commercial AWS regions when the key has the required Bedrock permissions. If the test reports `AccessDeniedException`, confirm that the key can invoke Nova Micro in `us-east-1`; an organization policy or restricted account may require an administrator to grant model access.

For prices, a nonstop-month estimate, and the monthly stop, see [What it costs](#what-it-costs).

## Optional OpenAI or Anthropic cleanup

1. Create an API key in the [OpenAI dashboard](https://platform.openai.com/api-keys) or the [Claude Console](https://platform.claude.com/settings/keys).
2. Open WorkFlow → Settings → **AI** and choose **OpenAI** or **Anthropic** as the **Provider**.
3. Paste the key into the secure field and select **Save & Test**. The key is saved to Keychain only after the test succeeds, and each provider keeps its own key.

OpenAI runs on `gpt-6-luna` and Anthropic on `claude-haiku-5-5`, WorkFlow's recommended cleanup models.

A rate limit, server error, dropped connection or unusable reply gets one second try within the timeout. If the key is rejected, the account is out of quota, the second try fails too, or the reply is late or would change your meaning, the dictation keeps its original transcript; in a long dictation sent in parts, only the part that failed keeps it and History marks the dictation Partly cleaned. Usage bills to your OpenAI or Anthropic account; WorkFlow reports tokens but doesn't estimate their prices, and the monthly stop applies only to Amazon Bedrock.

## Optional Azure OpenAI cleanup

1. Deploy a small chat model in [Microsoft Foundry](https://ai.azure.com) and note its deployment name.
2. Open WorkFlow → Settings → **AI** and choose **Azure OpenAI** as the **Provider**.
3. Enter the resource endpoint, for example `https://YOUR-RESOURCE.openai.azure.com`, and the deployment name.
4. Paste the resource key into the secure field and select **Save & Test**. For an o-series or GPT-5 deployment, turn on **Reasoning deployment** first.

The key is kept for that endpoint only. If you change to another one, WorkFlow asks for its key.

Usage bills to your Azure subscription; WorkFlow reports tokens but does not estimate Azure prices.

## If your shortcut does nothing

- Confirm WorkFlow is running in the menu bar.
- If you selected `Fn` or another modifier, enable WorkFlow under System Settings → Privacy & Security → Input Monitoring.
- If the emoji picker, an input source switch, or macOS Dictation also opens with `Fn`, set System Settings → Keyboard → Press 🌐 key to **Do Nothing**.
- In WorkFlow → Settings → **Shortcut**, confirm the key. Hold it to talk, or tap it to start and tap again to stop.
- WorkFlow detects a newly granted Input Monitoring permission and activates the shortcut automatically.

If text is copied but not pasted, re-enable Accessibility. The newest transcript remains on the clipboard by default, so Command-V is a safe fallback.
