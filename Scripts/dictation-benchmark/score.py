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
MARKS = {BOUNDARY, "(", ")"}
# The operand rule, shared by "-", "\u2212" and a spoken minus: right after
# a number, a one-letter variable, a closing parenthesis or one of these words
# a minus is subtraction; anywhere else it is a sign ("x equals minus 3",
# "negative 3"), so the number score keeps -3 apart from 3. See _is_operand.
OPERANDS = {"squared", "cubed", "pi", "factorial"}
NUMBER_WORDS = "|".join(sorted(set(UNITS) | set(TENS) | set(SCALES)))
# A whole result after "is" or "equals": a whole numeral (its decimal point
# and grouping commas included) or a run of number words, then the end, a
# mark that is not part of the number, or "and" starting the next clause. So
# "5! is 120 and 10 choose 2" and "5! is one hundred twenty." qualify, with or
# without a comma, but "We need 3! Is one enough?" and "Is 1.5 enough?" do not.
RESULT = (rf"(?:\(|(?:\d+(?:[.,]\d+)*(?![.,]?\d)|(?:{NUMBER_WORDS})(?:[\s-]+(?:{NUMBER_WORDS}|and|point))*)"
          r"(?=\s*(?:$|[^\w\s]|and\b)))")
# Lookbehinds must be fixed width, so each operand word gets its own.
AFTER_OPERAND_HYPHEN = re.compile(
    "(?:" + "|".join([r"(?<=[\d)])", r"(?<=\b[a-z])"] + [rf"(?<=\b{w})" for w in sorted(OPERANDS)]) + ")"
    r"\s*-\s*(?=[\d(]|[a-z]\b)")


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
        # Subtraction needs a left operand right before it: a number, a
        # variable, "squared" or a closing parenthesis. After a boundary
        # ("(-2, -3)"), an opening parenthesis or a word, it is a sign.
        if t in ("negative", "minus") and is_number(nxt) and not nxt.startswith("-") and (
                t == "negative" or not _is_operand(before)):
            signed.append("-" + nxt); i += 2
        else:
            signed.append(t); i += 1
    return signed


def _is_operand(token):
    return is_number(token) or (len(token) == 1 and token.isalpha()) or token in OPERANDS or token == ")"


def _group_thousands(t):
    """Drops thousands commas from whole numbers outside parentheses, where a
    comma separates the parts of a point: "$12,500," is 12500, while "(1,234)",
    "( 1,234)" and "(2.5,800)" keep two numbers."""
    out, depth = [], 0
    for piece in re.split(r"([()])", t):
        if piece == "(":
            depth += 1
        elif piece == ")":
            depth = max(0, depth - 1)
        elif depth == 0:
            piece = re.sub(r"(?<![\d.])\d{1,3}(?:,\d{3})+(?!\d)", lambda m: m.group().replace(",", ""), piece)
        out.append(piece)
    return "".join(out)


def tokenize(text):
    """normalize() with its boundaries kept: "|" for punctuation and "(" ")"
    for groups. quantities() reads these so a phrase never spans a sentence."""
    # "!" is a factorial only before more of the expression: an operator, or
    # "is" or "equals" and a whole result (RESULT). A bare number or a question
    # after it ("We need 3! 2 won't do.", "We need 3! Is one enough?") starts
    # a new sentence.
    t = re.sub(rf"(\d)!(?=\s*(?:[=+*/\u00d7\u00f7\u2212-]|(?:is|equals)\s+{RESULT}))",
               r"\1 factorial ", text, flags=re.IGNORECASE)
    t = t.lower()
    t = t.replace("\u2019", "'")
    for symbol, words in SYMBOLS:
        t = t.replace(symbol, words)
    t = re.sub(r"\^\s?2\b", " squared ", t)
    t = re.sub(r"\^\s?3\b", " cubed ", t)
    t = re.sub(r"\^\s?(\d+)", r" to the \1 ", t)
    # A dollar amount keeps its grouping even inside parentheses: "($12,500)".
    t = re.sub(r"\$\s?(\d{1,3}(?:,\d{3})+|\d+|(?=\.\d))(\.\d+)?",
               lambda m: m.group(1).replace(",", "") + (m.group(2) or "") + " dollars", t)
    t = t.replace("%", " percent")
    t = _group_thousands(t)
    t = re.sub(r"(\d+)(st|nd|rd|th)\b", r"\1", t)
    t = re.sub(r"(\d)\s*([ap])\.?\s?m\b\.?", r"\1 \2m ", t)
    t = re.sub(r"\b([ap])\.\s?m\.", r"\1m", t)
    t = re.sub(r"(\d):00\b", r"\1", t)
    t = re.sub(r"(\d):(\d\d)", r"\1 \2", t)
    t = re.sub(r"(?<![\d.])\.(\d)", r"0.\1", t)
    t = re.sub(r"(\d)\s*/\s*(\d)", r"\1 over \2", t)
    t = re.sub(r"\b([a-z])\(", r"\1 of (", t)
    t = re.sub(r"(\d)([a-z])", r"\1 \2", t)
    # A hyphen becomes "minus" in an arithmetic position: after an operand
    # (the operand rule above) and before a number, a variable or "(";
    # attached to a number or "(" after a space; or spaced or attached at the
    # start or after "(", "=" or ",". The sign pass then reads it exactly as it
    # reads "\u2212". Between words a hyphen joins them, as in "twenty-one" and
    # "y-intercept", and a spaced dash in prose ("coming - 3 pizzas") is
    # punctuation.
    t = AFTER_OPERAND_HYPHEN.sub(" minus ", t)
    t = re.sub(r"(?:^|(?<=[(=,])|(?<=\bequals))\s*-\s*(?=[\d(])", " minus ", t)
    t = re.sub(r"(?<=\s)-(?=[\d(])", " minus ", t)
    t = re.sub(r"(?<=[a-z])-(?=[a-z])", " ", t)
    # Written decimals stay one token; every other mark is a boundary.
    t = re.sub(r"(?<=\d)\.(?=\d)", "\0", t)
    # Parentheses stay tokens until signs are read, so "3 (4) 5" stays three
    # numbers and "(x + 1) - 3" stays a subtraction.
    t = re.sub(r"([()])", r" \1 ", t)
    t = re.sub(r"[^a-z0-9'\0() ]+", f" {BOUNDARY} ", t)
    t = t.replace("\0", ".").replace("'", "")
    return _join_numbers(words_to_digits(_read_tokens(t.split())))


def normalize(text):
    return [w for w in tokenize(text) if w not in MARKS]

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
    """In-order match: the length of the longest subsequence common to ref
    and hyp (matches may skip items on either side), and hyp's items outside
    it. Swapped endpoints keep one of two; the other counts as extra.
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
    """The numbers and the operations in tokenize() output, whose boundaries
    keep a phrase inside one sentence or group. A signed number
    also counts a minus; "greater than" and "less than" count as comparisons,
    and "to the N" and "N choose K" count only after an operand, by the operand
    rule at OPERANDS."""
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
        elif w == "to" and nxt == "the" and i + 2 < len(tokens) and is_number(tokens[i + 2]) and _is_operand(prev):
            operations.append("power")
        elif w == "choose" and _is_operand(prev) and (is_number(nxt) or (len(nxt) == 1 and nxt.isalpha())):
            operations.append("choose")
    return numbers, operations


def score(pairs):
    """Pooled counts. Words recognized on an empty reference (silence, noise)
    are insertions in the pooled rate and are also counted on their own in
    empty_refs and empty_ref_words. First and last words are checked only on
    the edge_utts references that have words. wer is None when no reference
    has words, and wer95 is None then and when errors outnumber words.

    The number and operator score is per utterance and in order: numbers
    counts the reference's numbers, numbers_ok the longest subsequence of them
    the hypothesis has in the same order, and numbers_extra the hypothesis's
    numbers outside that subsequence, a reordered one included; operators the
    same for the operations quantities() reads."""
    tot = collections.Counter(); first = last = n = edges = empty = empty_words = 0
    for ref, hyp in pairs:
        rt, ht = tokenize(ref), tokenize(hyp)
        r, h = [w for w in rt if w not in MARKS], [w for w in ht if w not in MARKS]
        ops = align(r, h); tot += ops; tot["N"] += len(r); n += 1
        (rn, ro), (hn, ho) = quantities(rt), quantities(ht)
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
