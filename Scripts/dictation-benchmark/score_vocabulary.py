"""Scores VocabularyBoostingBenchmarkTests rows: term error rate, corrections
and false replacements per cell, the time boosting adds, and memory.

Usage: python3 -I score_vocabulary.py <refs.json> <vocabulary.json> <rows.jsonl> [--groups sentences.tsv]

- Term error rate: of the vocabulary terms the references contain, the share
  the recognized text does not write with the term's exact spelling (case
  and inner punctuation count; surrounding punctuation does not).
- A replacement is a stretch of words a boosted cell writes differently from
  the unboosted ("off") text of the same recording and iteration.
  It is a correction when the off words there were wrong against the
  reference and the new words hold a vocabulary term and are exactly the
  reference's words at that place (the reference words between the nearest
  off words matched to the reference on either side); it is a false
  replacement when any off word it changed was right against the
  reference, or its new words are not the reference's at that place.
  Words are compared lowercased without punctuation.
- Added time: a boosted call's time minus the off call's, per recording and
  iteration. Iteration 0 is printed apart, as a first use.
"""
import collections, csv, difflib, json, math, re, sys


def words(text):
    return [w for w in (re.sub(r"[^\w'-]", "", t).lower() for t in text.split()) if w]


def spelled(text):
    """Tokens with surrounding punctuation removed, case kept."""
    return [t for t in (t.strip(".,!?;:\"()") for t in text.split()) if t]


def count_term(tokens, term):
    parts = term.split()
    return sum(1 for i in range(len(tokens) - len(parts) + 1) if tokens[i:i + len(parts)] == parts)


def alignment(ref, hyp):
    """The reference index each hypothesis word is matched to, or None."""
    matched = [None] * len(hyp)
    for block in difflib.SequenceMatcher(a=ref, b=hyp, autojunk=False).get_matching_blocks():
        for k in range(block.size):
            matched[block.b + k] = block.a + k
    return matched


def reference_span(matched, ref_len, i1, i2):
    """The reference words that hypothesis words i1..i2 stand in for: those
    between the nearest matched hypothesis words before and after."""
    left = next((matched[i] + 1 for i in range(i1 - 1, -1, -1) if matched[i] is not None), 0)
    right = next((matched[i] for i in range(i2, len(matched)) if matched[i] is not None), ref_len)
    return left, max(left, right)


def replacements(ref, off, on, terms):
    """(corrections, false replacements, changed stretches) between off and on."""
    ref_w, off_w, on_w = words(ref), words(off), words(on)
    matched = alignment(ref_w, off_w)
    term_words = [words(t) for t in terms]
    fixes, false, changes = 0, 0, []
    for tag, i1, i2, j1, j2 in difflib.SequenceMatcher(a=off_w, b=on_w, autojunk=False).get_opcodes():
        if tag == "equal":
            continue
        new = on_w[j1:j2]
        new_is_term = any(new[k:k + len(t)] == t for t in term_words for k in range(len(new) - len(t) + 1))
        left, right = reference_span(matched, len(ref_w), i1, i2)
        in_ref = new == ref_w[left:right]
        broke_right = any(m is not None for m in matched[i1:i2])
        good = new_is_term and in_ref and not broke_right
        fixes += good
        false += not good
        changes.append((" ".join(off_w[i1:i2]), " ".join(new), "fix" if good else "FALSE"))
    return fixes, false, changes


def percentile(values, q):
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, math.ceil(q * len(ordered)) - 1))]


def main(argv):
    refs = json.load(open(argv[0]))
    terms = sorted({e["replacement"].strip() for e in json.load(open(argv[1]))}, key=len, reverse=True)
    rows = [json.loads(line) for line in open(argv[2]) if line.strip()]
    groups = {}
    if "--groups" in argv:
        with open(argv[argv.index("--groups") + 1], newline="") as f:
            groups = {r["id"]: r["label"] for r in csv.DictReader(f, delimiter="\t")}

    for row in rows:
        if row["fixture"] == "-":
            extra = f" {row['wallSeconds'] * 1000:.0f} ms" if row["wallSeconds"] else ""
            print(f"{row['cell']:20} footprint {row['rssBytes'] / 2**20:.1f} MiB{extra}")

    calls = {(r["cell"], r["fixture"], r["iteration"]): r for r in rows if r["fixture"] in refs}
    cells = sorted({c for c, _, _ in calls})
    for cell in cells:
        keys = [k for k in calls if k[0] == cell]
        total = missed = fixes = false = 0
        per_group = collections.Counter()
        added, added_first, per_second = [], [], []
        for _, fixture, iteration in sorted(keys, key=lambda k: (k[2], k[1])):
            row = calls[(cell, fixture, iteration)]
            ref, hyp = refs[fixture], row["text"]
            ref_t, hyp_t = spelled(ref), spelled(hyp)
            for term in terms:
                n = count_term(ref_t, term)
                total += n
                missed += max(0, n - count_term(hyp_t, term))
            off = calls.get(("off", fixture, iteration))
            if cell == "off" or off is None:
                continue
            f, x, changes = replacements(ref, off["text"], hyp, terms)
            fixes += f
            false += x
            per_group[groups.get(fixture, "all")] += x
            for before, after, verdict in changes:
                if iteration == 0:
                    print(f"  {cell} {fixture}: '{before}' -> '{after}' {verdict}")
            delta = row["wallSeconds"] - off["wallSeconds"]
            (added_first if iteration == 0 else added).append(delta)
            if iteration > 0:
                per_second.append(delta / row["audioSeconds"])
        iterations = len({k[2] for k in keys})
        line = (f"{cell:14} term error {missed}/{total} = {100 * missed / total:.1f}%" if total
                else f"{cell:14} no reference terms")
        if cell != "off":
            line += f", corrections {fixes}, false replacements {false} over {iterations} iterations"
            if groups:
                line += " (" + ", ".join(f"{g} {n}" for g, n in sorted(per_group.items())) + ")"
            if added:
                line += (f"; added ms p50 {1000 * percentile(added, 0.5):.0f} p95 {1000 * percentile(added, 0.95):.0f}"
                         f" max {1000 * max(added):.0f}, per audio second p50 {1000 * percentile(per_second, 0.5):.1f}")
            if added_first:
                line += f"; first use p50 {1000 * percentile(added_first, 0.5):.0f}"
        print(line)


if __name__ == "__main__":
    main(sys.argv[1:])
