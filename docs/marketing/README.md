# Sharing the dictation guide

These are drafts for sharing [Dictation on a Mac without a subscription](../../site/dictation-without-a-subscription.html), the guide page on WorkFlow's site, in X and Reddit threads. Nothing here is posted automatically; a person posts each reply by hand from their own account.

- [posts.md](posts.md): one draft reply for each reason to try WorkFlow.
- [tester-invite.md](tester-invite.md): the message inviting up to 10 people to set WorkFlow up with the maker.
- [tracking-sheet.csv](tracking-sheet.csv): the empty sheet that records which posts lead to someone dictating, and who is still dictating a week later.

## Where to post

- Only reply in a thread where someone asked about dictation, voice typing or a dictation app on a Mac.
- Only where the forum allows a maker to mention their own app. Read each subreddit's sidebar rules before replying; when the rules are unclear, post the guide's advice without naming WorkFlow, or skip the thread.
- Answer the person's question first, in full, so the reply helps even if they never click anything. Then one line: "I'm building a Mac dictation app, WorkFlow."
- One reason per post. Never stack all three.

## The three reasons

| ID | Reason | What it rests on |
| --- | --- | --- |
| D | Your audio stays on your Mac | Speech-to-text runs on the Mac with Parakeet or Whisper (README, Privacy) |
| E | No subscription | WorkFlow is free; cleanup is optional and can use a ChatGPT or Claude plan you already pay for, Ollama, or pay-per-use Bedrock (README, What it costs) |
| F | It writes the way each app wants | Custom filters and Auto (README, Features) |

Number posts by reason in the order they go out: D1, D2, E1, F1 and so on. The ID lives only in the tracking sheet, never in a link.

## Ready gate

The short version of a post (guide only) is always fine. The longer version, with a 15-second clip and an invitation to 10 testers, is used only when all of these hold:

- A WorkFlow release is published on GitHub Releases.
- `brew install --cask picturesuo/tap/workflow` installs it on a Mac that never had WorkFlow.
- The clip is recorded from a real dictation on a real Mac, not staged text.

If any of these is missing, stick to the guide.

## What is measured

Two actions matter, and both count only when the person tells you:

1. **First cleaned-up dictation.** The person says their first dictation with cleanup on landed where they were typing. Record the date they told you.
2. **Still dictating on day 7.** Seven days after their first cleaned-up dictation, ask once, only if they agreed to be asked: "Are you still dictating with WorkFlow? Yes or no is plenty." Record their answer, or "no answer".

Views and likes come from X's and Reddit's own counters and are a bonus, not the goal. A tester may choose to read out the "minutes saved this month" figure from WorkFlow's main window; record it only if they offer it.

## Never collected

- Tracking pixels, cookies, link IDs or URL parameters in shared links.
- Device IDs, advertising IDs, fingerprints or IP addresses.
- Reports sent automatically from the app. WorkFlow sends none.
- Retargeting or lookalike audience lists.
- Anything about a person beyond their public handle, the dates they told you, and what they chose to say.

## Keep the filled sheet private

The sheet in this repository stays empty. Copy it somewhere private before adding anyone's handle, and delete a person's row if they ask.
