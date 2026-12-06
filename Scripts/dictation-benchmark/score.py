"""Word error rate with a stated normalization; see normalize() and README.md."""
import json, re, sys, collections, math

UNITS = {w: i for i, w in enumerate("zero one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen".split())}
TENS = {w: 10 * i for i, w in enumerate("_ _ twenty thirty forty fifty sixty seventy eighty ninety".split()) if w != "_"}
ORD = {"first": "one", "second": "two", "third": "three", "fourth": "four", "fifth": "five", "sixth": "six", "seventh": "seven",
       "eighth": "eight", "ninth": "nine", "tenth": "ten", "eleventh": "eleven", "twelfth": "twelve", "thirteenth": "thirteen",
       "fourteenth": "fourteen", "fifteenth": "fifteen", "twentieth": "twenty", "thirtieth": "thirty"}
MONTHS = set("january february march april may june july august september october november december".split())
SCALES = {"hundred": 100, "thousand": 1000, "million": 1_000_000}

def words_to_digits(tokens):
    out, i = [], 0
    while i < len(tokens):
        t = tokens[i]
        if t in UNITS or t in TENS:
            total, current, j = 0, 0, i
            last = None
            while j < len(tokens):
                w = tokens[j]
                if w in TENS and last in (None, "scale"):
                    current += TENS[w]; last = "tens"
                elif w in UNITS and (last in (None, "scale") or (last == "tens" and UNITS[w] < 10)):
                    current += UNITS[w]; last = "unit"
                elif w in SCALES and last in ("unit", "tens"):
                    if SCALES[w] == 100:
                        current *= 100
                    else:
                        total += current * SCALES[w]; current = 0
                    last = "scale"
                elif w == "and" and last == "scale" and j + 1 < len(tokens) and (tokens[j+1] in UNITS or tokens[j+1] in TENS):
                    pass
                else:
                    break
                j += 1
            out.append(str(total + current)); i = j
        else:
            out.append(t); i += 1
    return out

# Fraction denominators: "one eighth" and "1/8" both read as "1 over 8". Only
# after a number, so "the third day" and "June fourth" stay ordinals; "second"
# is left out because "one second" is a duration far more often than a half.
DENOMINATORS = {"half": 2, "halves": 2, "third": 3, "thirds": 3, "quarter": 4, "quarters": 4, "fourth": 4, "fourths": 4,
                "fifth": 5, "fifths": 5, "sixth": 6, "sixths": 6, "seventh": 7, "sevenths": 7, "eighth": 8, "eighths": 8,
                "ninth": 9, "ninths": 9, "tenth": 10, "tenths": 10, "twelfth": 12, "twelfths": 12}
SYMBOLS = [("\u2212", " minus "), ("+", " plus "), ("=", " equals "), ("\u00d7", " times "), ("\u00b7", " times "),
           ("*", " times "), ("\u00f7", " divided by "), ("\u00b2", " squared "), ("\u00b3", " cubed "),
           ("\u03c0", " pi "), ("\u221a", " square root of "), ("\u00b0", " degrees "), ("<", " less than "),
           (">", " greater than ")]
# The operator score names each operation once, however it was said or
# written: "multiply" and "times" are one operation, "<" reads as "less than".
OPERATORS = {"plus": "plus", "minus": "minus", "times": "times", "multiply": "times", "multiplied": "times",
             "over": "over", "divided": "divided", "divide": "divided", "equals": "equals", "squared": "squared",
             "cubed": "cubed", "root": "root", "factorial": "factorial", "pi": "pi"}
BOUNDARY = "|"
# After these a minus is subtraction; anywhere else it is a sign ("x equals
# minus 3", "negative 3"), so the number score keeps -3 apart from 3.
OPERANDS = {"squared", "cubed", "pi", "factorial"}


def is_number(token):
    return re.fullmatch(r"-?\d+(?:\.\d+)?", token) is not None


def _read_tokens(tokens):
    """Fractions and ordinals before number words become digits."""
    out = []
    for i, w in enumerate(tokens):
        prev = tokens[i - 1] if i else ""
        if w in DENOMINATORS and (prev in UNITS or (prev.isdigit() and int(prev) < 20)):
            out += ["over", str(DENOMINATORS[w])]
        elif w == "second" and prev in ("per", "a", "one", "1"):
            out.append(w)
        elif w == "first" and prev not in MONTHS and prev not in TENS and prev != "the":
            # "grab food first" and "First, book the flight" are not dates.
            out.append(w)
        else:
            out.append(ORD.get(w, w))
    return out


def _single_digit(token):
    return len(token) == 1 and token.isdigit()


def _join_numbers(tokens):
    """Spoken decimals, coordinates and digit strings, then signs, so a sign
    binds to the whole assembled number."""
    out, i = [], 0
    while i < len(tokens):
        t = tokens[i]
        nxt = tokens[i + 1] if i + 1 < len(tokens) else ""
        if t == "point" and nxt.isdigit():
            # Spoken only: written decimals arrive whole. "2 point 5 8" is 2.58
            # and a bare "point 5" is 0.5; the first group after "point" may be
            # any length, later ones are single digits.
            whole = out.pop() if out and out[-1].isdigit() else "0"
            frac, i = nxt, i + 2
            while i < len(tokens) and _single_digit(tokens[i]):
                frac += tokens[i]; i += 1
            out.append(f"{whole}.{frac}")
            continue
        if t == "comma" and out and is_number(out[-1]) and (is_number(nxt) or nxt in ("negative", "minus")):
            # "one comma two" is the written pair "1, 2".
            out.append(BOUNDARY); i += 1
            continue
        if _single_digit(t):
            # Three or more digits said one at a time ("four four one", "two oh
            # four") are one number; two stay apart, since "one two" is as often
            # two numbers as twelve. Punctuation leaves a boundary token, so
            # "1, 2, 3" stays three numbers.
            run, j = [t], i + 1
            while j < len(tokens):
                if _single_digit(tokens[j]):
                    run.append(tokens[j]); j += 1
                elif tokens[j] in ("oh", "o") and j + 1 < len(tokens) and _single_digit(tokens[j + 1]):
                    run.append("0"); j += 1
                else:
                    break
            if len(run) >= 3:
                out.append("".join(run)); i = j
                continue
        out.append(t)
        i += 1
    signed, i = [], 0
    while i < len(out):
        t, nxt = out[i], out[i + 1] if i + 1 < len(out) else ""
        before = signed[-1] if signed else ""
        # A boundary before the sign ("(-2, -3)") makes it a sign, not subtraction.
        if t in ("negative", "minus") and is_number(nxt) and not nxt.startswith("-") and (
                t == "negative" or not (is_number(before) or len(before) == 1 or before in OPERANDS)):
            signed.append("-" + nxt); i += 2
        else:
            signed.append(t); i += 1
    return signed


def normalize(text):
    # "5! is 120" is a factorial; "We need 3!" ends a sentence. Decided before
    # lowercasing, so a capital after "!" still marks a new sentence.
    t = re.sub(r"(\d)!(?=\s*[a-z0-9=+*/\u00d7\u2212(-])", r"\1 factorial ", text)
    t = t.lower()
    t = t.replace("\u2019", "'")
    for symbol, words in SYMBOLS:
        t = t.replace(symbol, words)
    t = re.sub(r"\^\s?2\b", " squared ", t)
    t = re.sub(r"\^\s?3\b", " cubed ", t)
    t = re.sub(r"\^\s?(\d+)", r" to the \1 ", t)
    t = re.sub(r"\$\s?([\d,\.]+)", r"\1 dollars", t)
    t = t.replace("%", " percent")
    # Only a whole number's thousands groups lose their commas, so "(1,2)",
    # "(1,234)" and "(2.5,800)" keep their parts apart.
    t = re.sub(r"(?<![\d.,(])\d{1,3}(?:,\d{3})+(?![\d,])", lambda m: m.group().replace(",", ""), t)
    t = re.sub(r"(\d+)(st|nd|rd|th)\b", r"\1", t)
    t = re.sub(r"(\d)\s*([ap])\.?\s?m\b\.?", r"\1 \2m ", t)
    t = re.sub(r"\b([ap])\.\s?m\.", r"\1m", t)
    t = re.sub(r"(\d):00\b", r"\1", t)
    t = re.sub(r"(\d):(\d\d)", r"\1 \2", t)
    t = re.sub(r"(?<![\d.])\.(\d)", r"0.\1", t)
    t = re.sub(r"(\d)\s*/\s*(\d)", r"\1 over \2", t)
    t = re.sub(r"\b([a-z])\(", r"\1 of (", t)
    t = re.sub(r"(\d)([a-z])", r"\1 \2", t)
    # A hyphen is subtraction or a sign only beside a number or a one-letter
    # variable; between words it joins them, as in "twenty-one" and
    # "y-intercept", and a dash in prose is punctuation.
    t = re.sub(r"(?<=[\d)])\s*-\s*(?=\d|[a-z]\b|\()", " minus ", t)
    t = re.sub(r"\b([a-z])\s*-\s*(?=\d|[a-z]\b)", r"\1 minus ", t)
    t = re.sub(r"\b(squared|cubed|pi)\s*-\s*(?=\d|[a-z]\b)", r"\1 minus ", t)
    t = re.sub(r"(?:^|(?<=[\s(=,]))-(?=\d)", "negative ", t)
    t = re.sub(r"(?<=[a-z])-(?=[a-z])", " ", t)
    # Written decimals stay one token; every other mark is a boundary.
    t = re.sub(r"(?<=\d)\.(?=\d)", "\0", t)
    # Parentheses only group, so "(x + 1) - 3" stays a subtraction.
    t = re.sub(r"[()]", " ", t)
    t = re.sub(r"[^a-z0-9'\0 ]+", f" {BOUNDARY} ", t)
    t = t.replace("\0", ".").replace("'", "")
    toks = _join_numbers(words_to_digits(_read_tokens(t.split())))
    return [w for w in toks if w != BOUNDARY]

def align(ref, hyp):
    n, m = len(ref), len(hyp)
    d = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n + 1): d[i][0] = i
    for j in range(m + 1): d[0][j] = j
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i][j] = min(d[i-1][j] + 1, d[i][j-1] + 1, d[i-1][j-1] + (ref[i-1] != hyp[j-1]))
    i, j, ops = n, m, collections.Counter()
    while i > 0 or j > 0:
        if i > 0 and j > 0 and d[i][j] == d[i-1][j-1] + (ref[i-1] != hyp[j-1]):
            ops["S" if ref[i-1] != hyp[j-1] else "C"] += 1; i -= 1; j -= 1
        elif i > 0 and d[i][j] == d[i-1][j] + 1:
            ops["D"] += 1; i -= 1
        else:
            ops["I"] += 1; j -= 1
    return ops

def wilson(k, n, z=1.96):
    """Interval for k errors in n words, or None where a proportion is not
    defined: no words, or more errors than words."""
    if n == 0 or k > n: return None
    p = k / n; den = 1 + z*z/n; c = (p + z*z/(2*n)) / den; h = z*math.sqrt(p*(1-p)/n + z*z/(4*n*n)) / den
    return (max(0, c - h), min(1, c + h))

def _matched(ref, hyp):
    """In-order match: the longest run of ref's items hyp keeps in the same
    order, and hyp's items beyond those. Swapped endpoints keep one of two.
    Not align(): its edit distance scores a swap as two substitutions, with
    no item matched."""
    best = [0] * (len(hyp) + 1)
    for r in ref:
        diagonal = 0
        for j, h in enumerate(hyp, 1):
            diagonal, best[j] = best[j], diagonal + 1 if r == h else max(best[j], best[j - 1])
    ok = best[-1]
    return ok, len(hyp) - ok


def quantities(tokens):
    """The numbers and the operations in normalized tokens. A signed number
    also counts a minus; "greater than" and "less than" count as comparisons,
    and "to the N" and "N choose K" count only after a number or a variable."""
    numbers, operations = [], []
    for i, w in enumerate(tokens):
        prev, nxt = tokens[i - 1] if i else "", tokens[i + 1] if i + 1 < len(tokens) else ""
        if is_number(w):
            numbers.append(w)
            if w.startswith("-"):
                operations.append("minus")
        elif w in OPERATORS:
            operations.append(OPERATORS[w])
        elif w in ("greater", "less") and nxt == "than":
            operations.append(w)
        elif w == "to" and nxt == "the" and i + 2 < len(tokens) and is_number(tokens[i + 2]) and (
                is_number(prev) or len(prev) == 1):
            operations.append("power")
        elif w == "choose" and (is_number(prev) or len(prev) == 1) and (is_number(nxt) or len(nxt) == 1):
            operations.append("choose")
    return numbers, operations


def score(pairs):
    """Pooled counts. Words recognized on an empty reference (silence, noise)
    are insertions in the pooled rate and are also counted on their own in
    empty_refs and empty_ref_words. First and last words are checked only on
    the edge_utts references that have words. wer is None when no reference
    has words, and wer95 is None then and when errors outnumber words.

    The number and operator score is per utterance and in order: numbers
    counts the reference's numbers, numbers_ok how many of them the hypothesis
    has in the same order, numbers_extra the hypothesis's numbers beyond those; operators the
    same for OPERATORS words."""
    tot = collections.Counter(); first = last = n = edges = empty = empty_words = 0
    for ref, hyp in pairs:
        r, h = normalize(ref), normalize(hyp)
        ops = align(r, h); tot += ops; tot["N"] += len(r); n += 1
        (rn, ro), (hn, ho) = quantities(r), quantities(h)
        ok, extra = _matched(rn, hn); tot["numbers"] += len(rn); tot["numbers_ok"] += ok; tot["numbers_extra"] += extra
        ok, extra = _matched(ro, ho); tot["operators"] += len(ro); tot["operators_ok"] += ok; tot["operators_extra"] += extra
        if not r:
            empty += 1; empty_words += len(h)
            continue
        edges += 1
        first += bool(h) and h[0] == r[0]; last += bool(h) and h[-1] == r[-1]
    errs = tot["S"] + tot["D"] + tot["I"]
    return dict(utts=n, words=tot["N"], S=tot["S"], D=tot["D"], I=tot["I"], wer=errs / tot["N"] if tot["N"] else None,
                wer95=wilson(errs, tot["N"]), edge_utts=edges, first_ok=first, last_ok=last,
                empty_refs=empty, empty_ref_words=empty_words,
                **{k: tot[k] for k in ("numbers", "numbers_ok", "numbers_extra", "operators", "operators_ok", "operators_extra")})
