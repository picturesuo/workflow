# Make a WorkFlow filter as a person's agent

This guide is for a coding agent, such as Claude Code or Codex, that a person asks to make them a WorkFlow filter from their finished work, for example "Make a WorkFlow filter from Bio HW 4.pdf".

The agent writes one `.workflowfilter` file and opens it with WorkFlow. WorkFlow shows it on its **New filter** page, and nothing is saved until the person presses **Save filter**. WorkFlow then trains the filter from the files the agent listed, as **Teach from file** on a filter's page does: it asks **Send and propose rules** or **Only match my dictations** unless the person already said yes to that provider, and they **Keep** or **Skip** each proposed rule.

The file goes one way. WorkFlow reads it, never writes to it, and never answers the agent.

## Steps

1. Read the finished work's answer style with the script under [Read a file's answer style](#read-a-files-answer-style).
2. Write `NAME.workflowfilter` in the format below, anywhere the person can find it, such as next to their file.
3. Open it with WorkFlow:

   ```bash
   open -a WorkFlow "Bio HW answers.workflowfilter"
   ```

4. Tell the person to review the filter on **New filter** and press **Save filter** if they want it. The page lets them change the name, base filter, rules, digits and Auto words first. If a listed file is in Documents, Desktop or Downloads, macOS may ask them once to let WorkFlow read that folder.

If WorkFlow refuses the file, **New filter** says why at the top. Fix the file and open it again.

## Format

The file is one UTF-8 JSON object of at most 64 KB. An unknown key, a missing required key or a value of the wrong type refuses the whole file.

| Key | Required | Type | What it is |
| --- | --- | --- | --- |
| `workflow_filter` | yes | number | The format version: `1`. |
| `name` | yes | string | The filter's name, up to 40 characters, not Everyday, Technical, Homework or Writing. |
| `base_mode` | yes | string | The built-in filter it builds on: `everyday`, `technical`, `homework` or `writing`. |
| `instructions` | yes | string | Its rules, up to 500 characters: plain-language wording, punctuation and number style, each with a short example. Never ask it to answer, solve or add content. |
| `made_by` | yes | string | Who made the file, up to 40 characters, shown as "Made by …". |
| `digits` | no | true or false | Writes spoken quantities as digits on the Mac, as Homework does. Off when left out. |
| `auto_words` | no | list of strings | Up to 8 specific phrases, each up to 3 words and 30 characters, that let **Auto** pick this filter when two of them come up in one dictation. |
| `paste_style` | no | object | The look its dictations paste in: `font` (a font name), `size` (6 to 96 points, in whole or half points), `bold` and `italic` (true or false) and `color` (`#RRGGBB`; letter case doesn't matter). Each part is optional. A value WorkFlow would have to change, such as `#8B0` or 12.3 points, refuses the file. |
| `train_from` | no | list of strings | Up to 40 absolute paths of finished work to train from after Save: PDF, Word, RTF, OpenDocument or plain text. |

The file has no `id`, so it can only propose a new filter. A name, rule or Auto word the page doesn't accept, such as a name another filter already uses, shows the page's own message, and the person fixes it there before **Save filter** works.

Paste style applies in Google Docs and Slides in Chrome or Safari, Word, PowerPoint and Pages. Other apps get plain text.

## Example: answers under printed questions

A homework sheet prints each question, and the person dictates each answer under it. The answers are Times New Roman 12 pt, bold, dark red:

```json
{
  "workflow_filter": 1,
  "name": "Bio HW answers",
  "base_mode": "homework",
  "instructions": "Write each answer as complete sentences in plain past or present tense, for example “the mitochondria make ATP” becomes “The mitochondria make ATP.” Keep scientific terms exactly as said, such as “mRNA” and “ATP”.",
  "digits": true,
  "auto_words": ["mitochondria", "ribosome", "cell wall"],
  "paste_style": { "font": "Times New Roman", "size": 12, "bold": true, "color": "#8B0000" },
  "train_from": ["/Users/you/Documents/Bio HW 4.pdf"],
  "made_by": "Claude Code"
}
```

## Read a file's answer style

PDFKit, which ships with macOS, gives back each run of text in a PDF with its font, size, bold, italic and color. Save this as `read-style.swift` and run `swift read-style.swift "Bio HW 4.pdf" 2>/dev/null`, which hides log lines PDFKit prints:

```swift
import AppKit
import PDFKit

let pdf = PDFDocument(url: URL(fileURLWithPath: CommandLine.arguments[1]))!
for index in 0..<pdf.pageCount {
    let page = pdf.page(at: index)!
    guard let text = page.selection(for: page.bounds(for: .mediaBox))?.attributedString else { continue }
    text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
        let run = (text.string as NSString).substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !run.isEmpty, let font = attributes[.font] as? NSFont else { return }
        let traits = NSFontManager.shared.traits(of: font)
        var color = "none"
        if let rgb = (attributes[.foregroundColor] as? NSColor)?.usingColorSpace(.sRGB) {
            color = String(format: "#%02X%02X%02X", Int((rgb.redComponent * 255).rounded()),
                           Int((rgb.greenComponent * 255).rounded()), Int((rgb.blueComponent * 255).rounded()))
        }
        print("\(font.familyName ?? font.fontName) | \(font.pointSize) pt | bold \(traits.contains(.boldFontMask))"
            + " | italic \(traits.contains(.italicFontMask)) | \(color) | \(run.prefix(48))")
    }
}
```

Each line is one run. On the example sheet, the questions read `Helvetica | 12.0 pt | bold false | italic false | #000000` and the answers `Times New Roman | 12.0 pt | bold true | italic false | #8B0000`. Use the answers' values for `paste_style`, with the size rounded to the nearest half point. A scanned PDF has no text runs; ask the person for the style instead.

## Never touch

The agent's whole job is the one file above. It never reads, writes or changes:

1. History: recordings and transcripts.
2. API keys, the ChatGPT sign-in or anything in the Keychain.
3. Any other filter: the file format can't name, list, change or delete one.
4. Words.
5. Learned preferences, kept rules and what Auto learned: WorkFlow learns them from the listed files after Save, and from the person's own edits.
6. Settings, including the cost stop and the AI provider.
7. Which filter is in use.
8. The **Auto** switch.

WorkFlow's preferences hold every filter in one list, so writing them directly could change other filters while WorkFlow is writing them too. Saving a filter from a file never picks it or changes the **Auto** switch. With Auto on, as it is by default, Auto can choose the filter for a dictation that fits its Auto words or the files it trained from; the person can also pick it on its page.
