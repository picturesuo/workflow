"""Regression tests for score.py. Expected counts are worked out by hand from
the strings, not by calling the scorer's own alignment.

Run: python3 -I -m unittest discover -s Scripts/dictation-benchmark
"""
import csv
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from score import normalize, quantities, score, tokenize  # noqa: E402


def sentences(name):
    with open(os.path.join(HERE, "numbers-vs-math", name), newline="") as f:
        return list(csv.DictReader(f, delimiter="\t"))


class EmptyReferenceTests(unittest.TestCase):
    def test_words_on_an_empty_reference_are_insertions(self):
        s = score([("", "uh")])
        self.assertEqual((s["words"], s["S"], s["D"], s["I"]), (0, 0, 0, 1))
        self.assertEqual((s["empty_refs"], s["empty_ref_words"]), (1, 1))
        self.assertEqual((s["edge_utts"], s["first_ok"], s["last_ok"]), (0, 0, 0))

    def test_pooled_rate_keeps_hallucinated_words(self):
        # 2 reference words, both right, plus 2 words on silence: 2 errors in 2.
        s = score([("hello world", "hello world"), ("", "uh um")])
        self.assertEqual((s["words"], s["I"]), (2, 2))
        self.assertEqual(s["wer"], 1.0)
        self.assertEqual((s["empty_refs"], s["empty_ref_words"]), (1, 2))

    def test_silent_hypothesis_on_silence_is_correct(self):
        s = score([("", "")])
        self.assertEqual((s["S"], s["D"], s["I"], s["empty_ref_words"]), (0, 0, 0, 0))

    def test_first_and_last_word_count_only_spoken_references(self):
        s = score([("the cat sat", "a cat sat"), ("one two", "one"), ("", "uh"), ("go", "go")])
        self.assertEqual(s["edge_utts"], 3)
        # "a" != "the"; "one" == "one"; "go" == "go"
        self.assertEqual(s["first_ok"], 2)
        # "sat" == "sat"; "one" != "two"; "go" == "go"
        self.assertEqual(s["last_ok"], 2)

    def test_a_silent_hypothesis_misses_both_edges(self):
        s = score([("hello", "")])
        self.assertEqual((s["D"], s["edge_utts"], s["first_ok"], s["last_ok"]), (1, 1, 0, 0))


class OutOfRangeRateTests(unittest.TestCase):
    def test_more_errors_than_words_keeps_the_rate_and_has_no_interval(self):
        # 1 reference word, right, plus 2 words on silence: 2 errors in 1 word.
        s = score([("go", "go"), ("", "uh um")])
        self.assertEqual((s["words"], s["I"], s["wer"]), (1, 2, 2.0))
        self.assertIsNone(s["wer95"])

    def test_only_empty_references_have_no_rate(self):
        s = score([("", "uh um")])
        self.assertEqual((s["words"], s["I"], s["empty_ref_words"]), (0, 2, 2))
        self.assertIsNone(s["wer"])
        self.assertIsNone(s["wer95"])

    def test_every_word_wrong_still_has_an_interval(self):
        # Wilson for 1 error in 1 word at z = 1.96: lower bound
        # 1 / (1 + 1.96^2) = 0.2065, upper bound 1.
        low, high = score([("go", "stop")])["wer95"]
        self.assertAlmostEqual(low, 0.2065, places=4)
        self.assertAlmostEqual(high, 1.0, places=9)


class ReportTests(unittest.TestCase):
    """Runs report.py as a user does and reads its printed line per cell."""

    def report(self, refs, rows, *options):
        here = os.path.dirname(os.path.abspath(__file__))
        with tempfile.TemporaryDirectory() as folder:
            refs_path = os.path.join(folder, "refs.json")
            rows_path = os.path.join(folder, "results.jsonl")
            with open(refs_path, "w") as f:
                json.dump(refs, f)
            with open(rows_path, "w") as f:
                for row in rows:
                    f.write(json.dumps(row) + "\n")
            done = subprocess.run([sys.executable, "-I", os.path.join(here, "report.py"), refs_path, rows_path, *options],
                                  capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr)
        return {line.split()[0]: " ".join(line.split()) for line in done.stdout.splitlines()}

    def test_cells_where_a_proportion_is_undefined_still_report(self):
        refs = {"short": "go", "silence": "", "pair": "hello world"}
        lines = self.report(refs, [
            {"fixture": "short", "cell": "over", "text": "go"},
            {"fixture": "silence", "cell": "over", "text": "uh um"},
            {"fixture": "silence", "cell": "silent", "text": "uh um"},
            {"fixture": "pair", "cell": "plain", "text": "hello word"},
        ])
        # over: 2 insertions against 1 reference word, 200%.
        self.assertIn("words 1 S 0 D 0 I 2 WER 200.00% (95% n/a)", lines["over"])
        self.assertIn("silence words 2 in 1", lines["over"])
        # silent: 2 insertions against no reference words.
        self.assertIn("words 0 S 0 D 0 I 2 WER n/a (95% n/a)", lines["silent"])
        self.assertIn("silence words 2 in 1", lines["silent"])
        # plain: 1 substitution in 2 words; Wilson at z = 1.96 is
        # (0.5 +- 1.96 * sqrt(0.125 + 0.2401)) / 2.9208 with centre
        # 1.4604 / 2.9208 = 0.5, giving 9.45% to 90.55%.
        self.assertIn("words 2 S 1 D 0 I 0 WER 50.00% (95% 9.45-90.55%)", lines["plain"])

    def test_groups_split_cells_and_count_numbers(self):
        heldout = os.path.join(HERE, "numbers-vs-math", "heldout.tsv")
        refs = {"m20": "Log base two of thirty two equals five.", "e04": "The store has twenty percent off everything this weekend."}
        lines = self.report(refs, [
            {"fixture": "m20", "cell": "run", "text": "Log base 2 of 32 = 6."},
            {"fixture": "e04", "cell": "run", "text": "The store has 20% off everything this weekend."},
        ], "--groups", heldout)
        self.assertEqual(sorted(lines), ["run", "run/heldout/everyday", "run/heldout/math"])
        # m20: 3 numbers, 2 right and 6 extra; 1 operator (equals), right.
        self.assertIn("numbers 2/3 extra 1 operators 1/1 extra 0", lines["run/heldout/math"])
        # e04: 1 number, right; no operators.
        self.assertIn("numbers 1/1 extra 0 operators 0/0 extra 0", lines["run/heldout/everyday"])
        self.assertIn("numbers 3/4 extra 1 operators 1/1 extra 0", lines["run"])


class NumberReadingTests(unittest.TestCase):
    """The approved accuracy plan asks the scorer to read decimals, times and
    symbols the way they were said, so "2.5" is not an error against "two
    point five" and a wrong number or operation still is."""

    # Said as two numbers, so the scorer reads two: "twelve fifty" is 12 50
    # and "one twenty Main Street" is 1 20.
    SAID_AS_PAIRS = {"e09", "d23"}

    def test_every_sentence_reads_to_its_hand_written_numbers(self):
        for table in ("heldout.tsv", "dev.tsv"):
            for row in sentences(table):
                if row["id"] in self.SAID_AS_PAIRS:
                    continue
                # The table writes 7:30 and 1/2; the scorer reads each side of
                # a clock time or fraction as its own number.
                written = [part for value in row["numbers"].split("|") if value for part in re.split(r"[:/]", value)]
                with self.subTest(sentence=row["id"]):
                    self.assertEqual(sorted(quantities(tokenize(row["spoken"]))[0]), sorted(written))

    def test_digit_and_symbol_writing_matches_the_spoken_sentence(self):
        # Sentence: (written form, numbers in it, operations in it), counted by hand.
        written = {
            "m03": ("Solve for y when 4y \u2212 7 = twenty-one.", 3, 2),
            "m04": ("The slope between the points (1, 2) and (5,10) is 2.", 5, 0),
            "m08": ("If the probability of heads is 1/2, the chance of 3 heads in a row is 1/8.", 5, 2),
            "m17": ("5! is 120, and 10 choose 2 is 45.", 5, 2),
            "m18": ("The wavelength is 300 nanometers, so the frequency is about 1 \u00d7 10^15 hertz.", 4, 2),
            "m22": ("The sample variance is 2.5 and the standard deviation is about 1.58.", 2, 0),
            "e01": ("Can we move dinner to 7:30 on Friday? I already booked a table for 4.", 3, 0),
            "e06": ("Please call me back at extension 441 when you get a chance.", 1, 0),
            "e08": ("The meeting is on March 14th at 10 a.m. in room 204.", 3, 0),
            "d02": ("The equation 2x + 6 = 0 has one solution, x = -3.", 5, 4),
            "d03": ("Multiply both sides by 5 and divide by 2.", 2, 2),
            "d10": ("Let n be an integer > 2; prove n\u00b2 is greater than n.", 1, 3),
            "d12": ("The current through the resistor is .5 amps.", 1, 0),
        }
        spoken = {row["id"]: row["spoken"] for table in ("heldout.tsv", "dev.tsv") for row in sentences(table)}
        for key, (text, numbers, operations) in written.items():
            with self.subTest(sentence=key):
                s = score([(spoken[key], text)])
                self.assertEqual((s["S"], s["D"], s["I"]), (0, 0, 0), (normalize(spoken[key]), normalize(text)))
                self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (numbers, numbers, 0))
                self.assertEqual((s["operators"], s["operators_ok"], s["operators_extra"]), (operations, operations, 0))

    def test_a_wrong_operator_is_an_error(self):
        # m03 has the numbers 4, 7, 21 and the operators minus, equals.
        s = score([("Solve for y when four y minus seven equals twenty one.", "Solve for y when 4y + 7 = 21.")])
        self.assertEqual((s["S"], s["D"], s["I"]), (1, 0, 0))
        self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (3, 3, 0))
        self.assertEqual((s["operators"], s["operators_ok"], s["operators_extra"]), (2, 1, 1))

    def test_a_wrong_inequality_is_an_error(self):
        # d10 has greater, squared, greater; "<" swaps the second.
        s = score([("Let n be an integer greater than two; prove n squared is greater than n.",
                    "Let n be an integer greater than 2; prove n\u00b2 is less than n.")])
        self.assertEqual((s["operators"], s["operators_ok"], s["operators_extra"]), (3, 2, 1))

    def test_a_wrong_decimal_is_an_error(self):
        # m16 has the numbers 7.4 and 6.8; 6.3 is one wrong number, one word.
        s = score([("The pH of the solution dropped from seven point four to six point eight after adding the acid.",
                    "The pH of the solution dropped from 7.4 to 6.3 after adding the acid.")])
        self.assertEqual((s["S"], s["D"], s["I"]), (1, 0, 0))
        self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (2, 1, 1))

    def test_swapped_endpoints_are_errors(self):
        # Captain's choice on the review: match numbers and operations in
        # order. m16 with its two readings swapped keeps one of 7.4, 6.8.
        s = score([("The pH of the solution dropped from seven point four to six point eight after adding the acid.",
                    "The pH of the solution dropped from 6.8 to 7.4 after adding the acid.")])
        self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (2, 1, 1))

    def test_swapped_operations_are_errors(self):
        # m01's "plus three x minus ten" with plus and minus swapped.
        s = score([("x squared plus three x minus ten equals zero", "x\u00b2 \u2212 3x + 10 = 0")])
        self.assertEqual((s["operators"], s["operators_ok"], s["operators_extra"]), (4, 3, 1))

    def test_a_split_decimal_is_two_numbers(self):
        # m22's 1.58 recognized as "1.5 8": one wrong number and one extra.
        s = score([("about one point five eight", "about 1.5 8")])
        self.assertEqual((s["S"], s["D"], s["I"]), (1, 0, 1))
        self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (1, 0, 2))

    def test_a_lost_sign_is_a_wrong_number(self):
        # d11's determinant is -7; "7" drops the sign.
        s = score([("The matrix has determinant negative seven.", "The matrix has determinant 7.")])
        self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (1, 0, 1))
        self.assertEqual((s["operators"], s["operators_ok"]), (1, 0))

    def test_a_sign_binds_to_the_whole_spoken_number(self):
        # Written -2.5, -0.5 and -441 each read as one signed number, as said.
        for spoken, written in (("negative two point five", "-2.5"), ("negative point five", "-0.5"),
                                ("negative four four one", "-441")):
            with self.subTest(spoken=spoken):
                s = score([(spoken, written)])
                self.assertEqual((s["S"], s["D"], s["I"], s["numbers"], s["numbers_ok"]), (0, 0, 0, 1, 1))

    def test_signed_coordinates_keep_both_signs(self):
        # A point with two negative parts, spoken and in two written spacings.
        spoken = "the point negative two comma negative three"
        for written in ("the point (-2,-3)", "the point (-2, -3)", "the point (\u22122,\u22123)",
                        "the point minus two comma minus three"):
            with self.subTest(written=written):
                s = score([(spoken, written)])
                self.assertEqual((s["S"], s["D"], s["I"]), (0, 0, 0))
                self.assertEqual((s["numbers"], s["numbers_ok"], s["numbers_extra"]), (2, 2, 0))

    def test_commas_inside_a_point_are_separators(self):
        # Grouping commas belong to whole numbers outside a point: 12,500 is
        # one number, (1,234) and (2.5,800) are two each.
        self.assertEqual(quantities(tokenize("12,500 people at (1,234) and (2.5,800)"))[0],
                         ["12500", "1", "234", "2.5", "800"])
        self.assertEqual(quantities(tokenize("( 1,234) and (-1,234)"))[0], ["1", "234", "-1", "234"])
        # The synthetic corpus's numbers sentence: a comma right after 12,500.
        self.assertEqual(quantities(tokenize("the budget is $12,500, about 15% over plan"))[0], ["12500", "15"])

    def test_ascii_and_unicode_minus_read_alike(self):
        # The same subtractions written with "-" and with "\u2212".
        for ascii_form, unicode_form in (("x-(3)", "x \u2212 (3)"), ("5!-3", "5! \u2212 3"), ("x = -3", "x = \u22123")):
            with self.subTest(ascii=ascii_form):
                self.assertEqual(normalize(ascii_form), normalize(unicode_form))
        self.assertEqual(quantities(tokenize("x-(3)")), (["3"], ["minus"]))
        self.assertEqual(quantities(tokenize("5!-3")), (["5", "3"], ["factorial", "minus"]))

    def test_a_dollar_amount_in_parentheses_stays_one_number(self):
        self.assertEqual(quantities(tokenize("the fee ($12,500) is due"))[0], ["12500"])

    def test_a_cents_only_amount_keeps_its_dollars(self):
        self.assertEqual(normalize("it costs $.50"), normalize("it costs $0.50"))
        self.assertEqual(normalize("it costs $.50"), ["it", "costs", "0.50", "dollars"])

    def test_parentheses_keep_numbers_apart(self):
        self.assertEqual(quantities(tokenize("3 (4) 5"))[0], ["3", "4", "5"])
        self.assertEqual(quantities(tokenize("(x + 1) - 3")), (["1", "3"], ["plus", "minus"]))

    def test_prose_words_are_not_operations(self):
        # Ordinary sentences with "less", "to the first" and an exclamation.
        for prose in ("There is less noise here.", "Walk to the first stop.", "We need 3!",
                      "We need 3! then call.", "We need 3. Choose 2 people.", "We need 3! 2 won't do.",
                      "We need 3! Is one enough?", "We need 3! Is 1.5 enough?"):
            with self.subTest(prose=prose):
                self.assertEqual(quantities(tokenize(prose))[1], [])

    def test_factorial_before_a_spoken_result(self):
        # m17 with the factorial written and its result said.
        s = score([("Five factorial is one hundred twenty.", "5! is one hundred twenty.")])
        self.assertEqual((s["S"], s["D"], s["I"], s["operators"], s["operators_ok"]), (0, 0, 0, 1, 1))

    def test_factorial_without_the_comma_before_the_next_clause(self):
        # m17 as a recognizer might write it, with no comma before "and".
        self.assertEqual(quantities(tokenize("5! is 120 and 10 choose 2 is 45")),
                         (["5", "120", "10", "2", "45"], ["factorial", "choose"]))

    def test_a_dropped_choose_costs_an_operation(self):
        # m17's "ten choose two" written without the choose.
        s = score([("Five factorial is one hundred twenty, and ten choose two is forty five.",
                    "5! is 120, and 10 2 is 45.")])
        self.assertEqual((s["operators"], s["operators_ok"], s["operators_extra"]), (2, 1, 0))

    def test_digits_written_with_commas_stay_apart(self):
        # m19's vector "three comma four" written with three parts; joined
        # it would read as the one number 345.
        self.assertEqual(quantities(tokenize("the vector (3,4,5)"))[0], ["3", "4", "5"])

    def test_a_dash_in_prose_is_not_an_operation(self):
        # e09 with a dash: no operation was said, so none is scored.
        s = score([("I paid twelve fifty for lunch, which seems like a lot for a sandwich.",
                    "I paid 12 50 for lunch - which seems like a lot for a sandwich.")])
        self.assertEqual((s["S"], s["D"], s["I"], s["operators_extra"]), (0, 0, 0, 0))

    def test_a_spaced_dash_before_a_number_is_not_a_sign(self):
        # A prose dash between clauses; the count after it stays positive.
        self.assertEqual(quantities(tokenize("We have 12 people coming - 3 large pizzas should be enough")),
                         (["12", "3"], []))
        self.assertEqual(quantities(tokenize("Call me - (just kidding)")), ([], []))
        self.assertEqual(quantities(tokenize("x = - 3")), (["-3"], ["equals", "minus"]))


if __name__ == "__main__":
    unittest.main()
