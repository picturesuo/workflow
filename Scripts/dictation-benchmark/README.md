# Dictation benchmark

Measures how long the text takes after a dictation stops, and how close the text is to what was said, with the real Parakeet v3 model and WorkFlow's own coordinator. Nothing here uses the microphone, plays audio, calls a cleanup provider, or pastes.

## Corpora

- **Synthetic:** `make-synthetic-corpus.sh <folder>` writes short and long dictations with numbers, names, punctuation and pauses, plus silence and pink noise, using offline macOS speech synthesis. It also writes `refs.json` and prints each file's SHA-256. Synthetic speech is clean and its voices are correlated, so it shows wiring and timing, not real-world accuracy.
- **Numbers versus math:** `python3 -I make-numbers-math-corpus.py <folder>` speaks the sentence tables in `numbers-vs-math/` with offline macOS speech synthesis into 16 kHz mono WAV files named by sentence id, writes `refs.json`, and prints each file's SHA-256. The folder must be new or empty, since the benchmark suites read every WAV file in it. `heldout.tsv` holds 50 sentences (22 math or science, 22 everyday sentences with numbers, 6 ambiguous word problems) written before any routing rule; `dev.tsv` holds 30 (15 and 15) for tuning. Tune on dev only, so held-out scores stay honest. Each row names its voice and the numbers it says, as a person would write them.
- **Real speech:** download LibriSpeech test-clean (CC BY 4.0, <https://www.openslr.org/12>) into its own folder, then run `python3 -I make-librispeech-long.py <LibriSpeech/test-clean> <folder> gapped` for dictations of about 30, 60 and 120 s, with 0.4 s between utterances, or `... continuous` for about 60 s of speech with no pauses between utterances. Keep the audio private; it is not part of this repository.

## Runs

Build the test bundle in Release, since the app is installed in Release, then run one suite against a corpus folder with a per-run bundle identifier:

```bash
WORKFLOW_TEST_BUNDLE_ID="com.picturesuo.WorkFlow.fmtest.bench$$"
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild build-for-testing \
  -scheme OpenSuperWhisper -configuration Release -derivedDataPath build-bench \
  -clonedSourcePackagesDirPath SourcePackages -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO ENABLE_TESTABILITY=YES PRODUCT_BUNDLE_IDENTIFIER="$WORKFLOW_TEST_BUNDLE_ID"
TEST_RUNNER_WF_BENCH_CORPUS=<corpus folder> TEST_RUNNER_WF_BENCH_OUT=<results folder> \
TEST_RUNNER_WF_BENCH_LABEL=<name> TEST_RUNNER_WF_BENCH_ITERATIONS=3 \
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild test-without-building \
  -scheme OpenSuperWhisper -configuration Release -derivedDataPath build-bench \
  -clonedSourcePackagesDirPath SourcePackages -destination 'platform=macOS,arch=arm64' \
  CODE_SIGNING_ALLOWED=NO PRODUCT_BUNDLE_IDENTIFIER="$WORKFLOW_TEST_BUNDLE_ID" \
  -only-testing:OpenSuperWhisperTests/LiveDictationBenchmarkTests
```

The suites skip unless `TEST_RUNNER_WF_BENCH_CORPUS` is set. `LongFormPathComparisonTests` also needs the Parakeet v3 model without touching the shared FluidAudio cache: set `TEST_RUNNER_WF_PARAKEET_DIR` to a complete private copy of the model folder, or, only on a disposable machine such as a CI runner, `TEST_RUNNER_WF_PARAKEET_DOWNLOAD=1` to let it download there. Without either it skips; with `TEST_RUNNER_WF_REQUIRE_PARAKEET=1` it fails instead.

- `LiveDictationBenchmarkTests` writes each file into a WAV at real time (`TEST_RUNNER_WF_BENCH_SPEED`, default 1) through AVAudioFile, the recorder's file writer, while the dictation is recognized live, then times `IndicatorViewModel.finishDictation` from the file closing to the delivered text, with cleanup off. The `offline` cell recognizes the same finished file without live recognition. Each row also records the offline text, so live and offline can be compared word for word. The recorder's stop tail comes before the file closes and is not in this clock.
- `LongFormPathComparisonTests` recognizes each file through FluidAudio's batch long-form path (`batch`), its sliding window (`sliding`), and WorkFlow's segmented path (`segmented`), chosen with `TEST_RUNNER_WF_BENCH_VARIANTS`. `batch-aac` and `segmented-aac` first write the file as AAC with WorkFlow's own History compressor, so `segmented,segmented-aac` compares word error on the audio History keeps against the original.
- `DictationLatencyBenchmarkTests` times the engine call alone, the coordinator's steps, and the read-only device queries made before a recording starts.
- `StopTailBenchmarkTests` checks the stop tail, which a hotkey dictation ends early when its speech had already ended at the release. Set `TEST_RUNNER_WF_BENCH_EXPECT_FIXTURES` to the corpus's WAV count; a different count fails the run. `testSkippedTailsKeepEveryLastWord` releases the key after every phrase, as the next phrase begins, and inside each utterance of the gapped LibriSpeech files (found from their 0.4 s of digital silence, not by the detector), and recognizes each early stop from the start of the recording twice, cut at the release and with the 0.25 s tail; any change to the last word fails. `testStopToText` stops the real recorder over a capture that writes the file at real time, with live recognition from capture start, and times stop and stop to delivered text with cleanup off. Build it once on the default branch with `OTHER_SWIFT_FLAGS='$(inherited) -DWF_BEFORE'` (copy this test file and `RecorderLifecycleTests.swift` there) and once on this branch, then alternate the two builds with `TEST_RUNNER_WF_BENCH_ITERATION` set per round. This branch's rows include a `stalled` arm whose detector never answers, which must still stop in 0.25 s.
- `CleanupWarmLiveTests` (no corpus; set `TEST_RUNNER_WF_LIVE_WARM` to `warm`, `cold`, `offline` or `stalled`, `TEST_RUNNER_WF_LIVE_WARM_PROVIDER` to `bedrock`, `anthropic` or `openAI`, and `TEST_RUNNER_WF_LIVE_WARM_GAP` to the seconds recorded) sends the first cleanup request after a dictation start to the provider's real cleanup address without a key or text, which the provider refuses unbilled, and records whether it reused the connection and its connect, TLS and first-byte times. Run one mode per test process, so each starts with no connection open.

## Scores

`python3 -I report.py <refs.json> <results.jsonl> [--label build] ...` prints, per cell, the word error rate with its 95% Wilson interval, substitutions, deletions and insertions, whether the first and last words match, and latency p50 and p95.

- First and last words are checked only on references that have words, and printed out of that count.
- Words recognized on an empty reference, such as the silence and noise fixtures, are insertions in the pooled word error rate. They are also printed on their own as `silence words`, so a hallucination on silence is never hidden in the pooled rate.
- The Wilson interval describes a proportion, so it prints as `n/a` when errors outnumber reference words, which insertions can cause. A cell whose references are all empty has no word error rate, and both print as `n/a`; its insertion and `silence words` counts are still printed.
- `numbers 61/70 extra 2` counts the reference's numbers the recognized text keeps in the same order (the longest common subsequence, which may skip numbers on either side), and the recognized numbers outside it, whether added or moved; `operators` does the same for operations: plus, minus (including a sign), times (also "multiply"), over, divided (also "divide"), equals, "greater than", "less than", squared, cubed, root, factorial, pi, and a power ("to the N") or "N choose K" right after an operand, within one sentence. A decimal is one number, so 2.5 for 2.8 is one wrong number, and a sign is part of its number, so 7 for -7 is one too. Order counts: "from 7.4 to 6.8" written as "from 6.8 to 7.4" scores 1 of 2 numbers with 1 extra, and a plus and minus swapped score as wrong operations.
- `--groups numbers-vs-math/heldout.tsv` (repeatable) also prints each cell split by table and label, such as `recognize-first/heldout/math`.
- `python3 -I -m unittest discover -s Scripts/dictation-benchmark` runs the scorer's own tests, which CI also runs.

Normalization before scoring, applied to the reference and the recognized text alike: lowercase; `$N` and `$.50` read as "N dollars" and "0.50 dollars" and `%` as "percent"; commas are removed from a dollar amount anywhere and from other thousands groups only outside parentheses, so `$12,500,` and `($12,500)` are one number while `(1,2)`, `(1,234)`, `(2.5,800)` and "one comma two" each read as two; parentheses separate numbers but not a subtraction, so `3 (4) 5` is three numbers and `(x + 1) - 3` subtracts; ordinal suffixes are removed; `+`, `−`, `=`, `×`, `*`, `÷`, `<`, `>`, `²`, `³`, `^n`, `π`, `√` and `°` read as words, `5!` reads as "5 factorial" when an operator, or "is" or "equals" and a whole written or spoken result follows, ending the clause or followed by "and", so "5! is one hundred twenty" and "5! is 120 and 10 choose 2" count while "We need 3! then call", "We need 3! 2 won't do." and "We need 3! Is 1.5 enough?" stay sentences, and `f(x)` as "f of x"; a hyphen reads as "minus" only in an arithmetic position: after an operand and before a number, a variable or `(`, attached to a number or `(` after a space, or at the start or after `(`, `=` or "equals", so "3-5 days" reads as "3 minus 5", while "twenty-one" and "y-intercept" keep their words and a spaced dash in prose, as in "coming - 3 pizzas", is punctuation; a minus, whether written `-` or `−` or said, is subtraction right after an operand (a number, a one-letter variable, a closing parenthesis, "squared", "cubed", "pi" or "factorial") and a sign anywhere else, binding to the whole number after it, so `-3`, "minus three" after "equals" and "negative three" all read as -3, "negative two point five" as -2.5, `(-2, -3)` as -2 and -3, and `x-(3)` and `5!-3` as subtractions; `a/b` between digits and "one eighth" both read as "1 over 8"; "a.m." and "10am" read as "10 am", `10:00` as 10 and `7:30` as "7 30", which is also how "seven thirty" reads; a written decimal such as `2.58` is one number, as are "two point five eight" and "point five" against `0.5`, while `2.5 8` stays two; three or more digits said one at a time, with "oh" as zero, are one number ("two oh four" is 204), while two stay apart; other punctuation is dropped and separates numbers; ordinal words become cardinals, except "first" outside a date and "second" after "per", "a" or "one"; and runs of number words become digits. British and American spellings are not merged, so "colour" against "color" counts as an error, and units are not expanded, so "m/s" against "meters per second" still counts. Amounts said as pairs stay pairs: "twelve fifty" reads as 12 50 and "one twenty Main Street" as 1 20, so `$12.50` and `120 Main Street` count as errors against them.

## Numbers-versus-math baseline

`numbers-vs-math/baseline-parakeet-v3.jsonl` holds Parakeet v3's text for the 80 clips, from `testRecognitionLatency` with one iteration on a Release test build, run on a GitHub-hosted macOS runner. Score it against a fresh `refs.json` with `python3 -I report.py <refs.json> numbers-vs-math/baseline-parakeet-v3.jsonl --groups numbers-vs-math/heldout.tsv --groups numbers-vs-math/dev.tsv`. Latency there is the runner's, so compare it only with runs on the same kind of machine; the text scores do not depend on the machine.

| Cell | Clips | Word error | Numbers | Operations |
| --- | --- | --- | --- | --- |
| held-out math | 22 | 1.55% (5 of 322) | 74/75, 0 extra | 32/32, 0 extra |
| held-out everyday | 22 | 3.87% (11 of 284) | 35/43, 4 extra | 0/1, 0 extra |
| held-out ambiguous | 6 | 0.00% (0 of 75) | 15/15, 0 extra | 1/1, 0 extra |
| dev math | 15 | 2.48% (4 of 161) | 26/27, 0 extra | 21/21, 0 extra |
| dev everyday | 15 | 5.63% (8 of 142) | 15/20, 2 extra | 0/0, 1 extra |
| all | 80 | 2.85% (28 of 984) | 165/180, 6 extra | 54/55, 1 extra |

Only three missed numbers are recognition errors: "two x" heard as "to x" (d02, m13) and "at eight" as "later" (d29). The other twelve are scoring penalties on text a reader would accept. Clock times written with a dot, such as "7.30" for "seven thirty", read as one decimal against the reference's two numbers: six held-out numbers (e01, e03, e21) and two dev numbers (d22). Spoken pairs read literally cost two each: `$12.50` for "twelve fifty" (e09, held out) and `120` for "one twenty" (d23, dev). Two scoring penalties fall on operations, not numbers: the scoreline `3-1` for "three to one" reads as a subtraction (d26, one extra), and the grade "A-" drops the reference's "minus" (e14, one missed).
