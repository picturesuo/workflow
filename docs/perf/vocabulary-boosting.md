# Vocabulary boosting

**Help Parakeet hear these words** (Settings > Personalize) checks each recognized piece against your vocabulary with FluidAudio's CTC vocabulary rescoring and a second, 98 MB model. This page shows what it gained and cost on a fixed set, and why it stays off by default.

## Rule

Boosting turns on by default only if it replaces no correctly heard word on the set, and its added time at the end of a dictation stays inside a documented budget.

- **False replacements:** zero at both vocabulary sizes with WorkFlow's settings. The first condition holds.
- **Budget:** the repository documents no stop-tail or key-up-to-text budget. `baseline.md` records the old fixed 250 ms tail and the time from key up to text, but not a limit for added work. Boosting adds a median of 2 ms and at most 136 ms per recognition (below), but with no documented figure to compare against, this page does not claim the second condition holds.

So boosting stays off by default. Turning it on is a product decision about the added time, not a correctness one.

## Set and machine

- **Recordings:** 120 sentences spoken by macOS voices. 22 name a vocabulary term (`term`), 10 contain a word that sounds like a term but is not one (`soundalike`), 8 have no term (`plain`), and 80 are the numbers and math dictations from the numbers corpus (`numbers`). Each was recognized 3 times in each arm, interleaved. The sentences are `Scripts/dictation-benchmark/vocabulary/sentences.tsv`.
- **Vocabularies:** `vocabulary.json`, 14 terms, and `vocabulary-small.json`, 10 terms. FluidAudio adds an acoustic rescue for 10 or fewer terms, so both sizes were measured.
- **Arms:** `off`; `dictation`, WorkFlow's settings (no added weight, similarity at least 0.7, acoustic rescue off); `dictation-rescue`, the same thresholds with the acoustic rescue left on; and `fluid-default`, FluidAudio's defaults.
- **Machine:** a GitHub-hosted Apple M2 Pro virtual machine, 5 CPUs, 14 GiB, macOS 26.7.2, with the Release build of the Parakeet v3 engine's piece-by-piece path.
- **Scoring:** `score_vocabulary.py`. A false replacement is any changed word that was right without boosting, or a change whose new words do not line up with the reference.

## Results

Term error counts vocabulary terms misheard, over every term occurrence in 3 iterations.

### 14 terms

| Arm | Term error | Corrections | False replacements |
|---|---|---|---|
| off | 54/90 (60.0%) | | |
| dictation | 48/90 (53.3%) | 6 | 0 |
| dictation-rescue | 48/90 (53.3%) | 6 | 0 |
| fluid-default | 18/90 (20.0%) | 36 | 15, all sound-alikes |

### 10 terms

| Arm | Term error | Corrections | False replacements |
|---|---|---|---|
| off | 30/63 (47.6%) | | |
| dictation | 27/63 (42.9%) | 3 | 0 |
| dictation-rescue | 24/63 (38.1%) | 6 | 234: 225 in numbers, 3 sound-alikes, 6 in term sentences |
| fluid-default | 3/63 (4.8%) | 21 | 432: 339 in numbers, 36 sound-alikes, 54 in term sentences, 3 plain |

The acoustic rescue writes a term over spoken numbers, because Parakeet writes numbers as digits that no term resembles ("60 miles" became "Postgres"). That is why WorkFlow turns it off. FluidAudio's defaults recover far more terms but also replace sound-alike words a person meant ("analytics" became "Qualtrics", "super base" became "Supabase"), which a dictation app cannot accept.

With WorkFlow's settings, boosting fixed spellings such as "twist" to "Tuist" and "syabhan" to "Siobhan" and changed nothing else.

### Time and memory

| | 14 terms | 10 terms |
|---|---|---|
| Added time per recognition, p50 / p95 / max | 2 / 81 / 136 ms | 2 / 78 / 103 ms |
| Added time per second of audio, p50 | 0.5 ms | 0.5 ms |
| CTC model load, once per launch | 180 ms | 338 ms |
| Rescorer build, once per vocabulary | 12 ms | 13 ms |

Most pieces skip the CTC pass, because FluidAudio's preflight finds no word that could be a term. The p95 and maximum are pieces that hold a candidate. With the acoustic rescue on, every piece of a 10-term list takes the pass, at a median of 102 ms.

The process footprint did not change consistently when the model loaded: it fell by 19 MiB in one run and rose by 5.4 MiB in the other, and an earlier run on a smaller machine showed a rise of 16 MiB. Core ML maps the model's weights from disk, so the footprint does not count all of them. The model takes 98 MB on disk, and WorkFlow releases it when boosting is turned off or another engine is chosen.

## Reproduce

See `Scripts/dictation-benchmark/README.md` under `VocabularyBoostingBenchmarkTests` for the corpus, environment and scoring commands.
