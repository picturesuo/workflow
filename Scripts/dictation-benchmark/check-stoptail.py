"""Judges the stop-tail benchmark's rows over every part of a split run.

testSkippedTailsKeepEveryLastWord can run as parts (WF_BENCH_SHARD=1), each
with some arms of some files; each part fails on its own cut words and
unwritten keeps, but only all parts together show coverage and accuracy.
This reads every part's stoptail-<label>.jsonl and fails unless:
  - every arm (clean, quiet-noise, edge-noise, noise) tried releases of every
    kind (finished, onset, speaking), on the expected number of files;
    that count is the files with at least one release, since a file ending
    on its last word leaves no room for the tail and writes no rows (44 for
    the full corpus: medium, numbers and short-command have none);
  - some finished release skipped the tail in clean and in quiet-noise;
  - no release was kept as unwritten, and no skip cut a word;
  - no skip of a finished release left out more of the reference sentence it
    ends than its tail, or read two or more of its words worse, and some were
    so scored in clean and quiet-noise, the arms that must skip (at 10 dB below
    the speech the rule keeps every tail). A single word read another way is
    printed, not failed; earlier sentences, and onset and speaking skips, are
    counted and printed but not gated, as the benchmark's own check explains.
It prints the counts per arm and kind, and every row the proof read checks:
each cut word, each skip whose clean edge rose more than the rule's 4 dB, and
each skip less accurate than its tail, in earlier sentences or the one it ends.

Usage: python3 -I check-stoptail.py --files <files with a release> <rows.jsonl> [...]
"""
import collections
import json
import sys

args = sys.argv[1:]
if len(args) < 3 or args[0] != "--files":
    sys.exit(__doc__)
expected_files, paths = int(args[1]), args[2:]
arms, kinds = ["clean", "quiet-noise", "edge-noise", "noise"], ["finished", "onset", "speaking"]
rows = [json.loads(line) for path in paths for line in open(path) if line.strip()]
seen = set()
for row in rows:
    key = (row["fixture"], row["arm"], row["kind"], row["release"])
    if key in seen:
        sys.exit(f"release judged twice, so parts overlap: {key}")
    seen.add(key)

count = collections.defaultdict(collections.Counter)
files = collections.defaultdict(set)
read = []
for row in rows:
    c = count[(row["arm"], row["kind"])]
    files[row["arm"]].add(row["fixture"])
    c["releases"] += 1
    c["unwritten"] += row["verdict"] == "kept_unwritten"
    if row["verdict"] != "skipped":
        continue
    c["skips"] += 1
    c["cutWords"] += row["cutWord"]
    if row["referenceWords"] >= 0:
        c["judged"] += 1
        c["skipErrors"] += row["skipErrors"]
        c["tailErrors"] += row["tailErrors"]
        c["skipWorse"] += row["skipErrors"] > row["tailErrors"]
        c["skipBetter"] += row["skipErrors"] < row["tailErrors"]
    if row["sentenceWords"] >= 0:
        c["sentences"] += 1
        c["sentenceSkipErrors"] += row["sentenceSkipErrors"]
        c["sentenceTailErrors"] += row["sentenceTailErrors"]
        c["lostEndings"] += row["sentenceSkipLost"] > row["sentenceTailLost"]
        c["worseByTwo"] += row["sentenceSkipErrors"] - row["sentenceTailErrors"] >= 2
    if (row["cutWord"] or row["edgeRiseDecibels"] > 4 or row["skipErrors"] > row["tailErrors"]
            or row["sentenceSkipErrors"] > row["sentenceTailErrors"]):
        read.append(row)

failures = []
fields = ["releases", "skips", "cutWords", "unwritten", "judged", "skipErrors", "tailErrors", "skipWorse", "skipBetter",
          "sentences", "sentenceSkipErrors", "sentenceTailErrors", "lostEndings", "worseByTwo"]
for arm in arms:
    total = collections.Counter()
    for kind in kinds:
        c = count[(arm, kind)]
        total.update(c)
        print(f"{arm} {kind}: " + " ".join(f"{f}={c[f]}" for f in fields))
        if c["releases"] == 0:
            failures.append(f"no {arm} {kind} releases")
        if c["unwritten"]:
            failures.append(f"{c['unwritten']} {arm} {kind} releases kept as unwritten")
        if c["cutWords"]:
            failures.append(f"{c['cutWords']} {arm} {kind} skips cut a word")
        if c["lostEndings"]:
            failures.append(f"{c['lostEndings']} {arm} {kind} skips left out more of the sentence they end than their tails")
        if c["worseByTwo"]:
            failures.append(f"{c['worseByTwo']} {arm} {kind} skips read two or more words of the sentence they end worse")
    print(f"{arm} all: " + " ".join(f"{f}={total[f]}" for f in fields) + f" files={len(files[arm])}")
    if len(files[arm]) != expected_files:
        failures.append(f"{arm} ran {len(files[arm])} files, not {expected_files}")
for arm in ["clean", "quiet-noise"]:
    if count[(arm, "finished")]["skips"] == 0:
        failures.append(f"no {arm} finished release skipped the tail")
    if count[(arm, "finished")]["sentences"] == 0:
        failures.append(f"no {arm} finished skip was scored on the sentence it ends")

for row in sorted(read, key=lambda r: (r["fixture"], r["release"], r["arm"])):
    print(f"read {row['fixture']} {row['arm']} {row['kind']} {row['release']:.2f} rise={row['edgeRiseDecibels']:.1f} overRoom={row['edgeOverRoomDecibels']:.1f} "
          f"overNoise={row['edgeOverNoiseDecibels']:.1f} cut={row['cutWord']} skipErrors={row['skipErrors']} "
          f"tailErrors={row['tailErrors']} sentenceSkipErrors={row['sentenceSkipErrors']} "
          f"sentenceTailErrors={row['sentenceTailErrors']} sentenceSkipLost={row['sentenceSkipLost']} "
          f"sentenceTailLost={row['sentenceTailLost']} | {row['skipText'][-60:]} | {row['tailText'][-60:]}")
for failure in failures:
    print("FAIL", failure)
sys.exit(1 if failures else 0)
