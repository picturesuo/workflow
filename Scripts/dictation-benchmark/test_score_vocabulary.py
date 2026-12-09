"""Tests for score_vocabulary.py. Expected counts are worked out by hand from
the strings, not by calling the scorer's own alignment.

Run: python3 -I -m unittest discover -s Scripts/dictation-benchmark
"""
import os
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from score_vocabulary import count_term, replacements, spelled  # noqa: E402

TERMS = ["Fable Orchestrator", "Kubernetes", "Tuist"]


class TermSpellingTests(unittest.TestCase):
    def test_spelling_and_case_count_but_surrounding_punctuation_does_not(self):
        tokens = spelled("Restart the Kubernetes cluster, then kubernetes. Kubernetes?")
        self.assertEqual(count_term(tokens, "Kubernetes"), 2)

    def test_a_two_word_term_counts_only_as_a_whole(self):
        self.assertEqual(count_term(spelled("The Fable Orchestrator runs."), "Fable Orchestrator"), 1)
        self.assertEqual(count_term(spelled("The Fable runs the Orchestrator."), "Fable Orchestrator"), 0)


class ReplacementTests(unittest.TestCase):
    def test_a_misheard_term_written_in_is_a_correction(self):
        fixes, false, _ = replacements(
            "Restart the Kubernetes cluster.", "Restart the cooper netties cluster.",
            "Restart the Kubernetes cluster.", TERMS)
        self.assertEqual((fixes, false), (1, 0))

    def test_a_correctly_heard_word_replaced_by_a_term_is_false(self):
        # "twist" was right; the reference has no Tuist.
        fixes, false, changes = replacements(
            "Serve the drink with a twist of lime.", "Serve the drink with a twist of lime.",
            "Serve the drink with a Tuist of lime.", TERMS)
        self.assertEqual((fixes, false), (0, 1))
        self.assertEqual(changes, [("twist", "tuist", "FALSE")])

    def test_unchanged_text_has_no_replacements(self):
        self.assertEqual(
            replacements("Run it now.", "Run it now.", "Run it now.", TERMS)[:2], (0, 0))

    def test_a_term_put_over_a_right_word_next_to_a_wrong_one_is_false(self):
        # "the" was right, "cooper netties" wrong; taking "the" too breaks a right word.
        fixes, false, _ = replacements(
            "Restart the Kubernetes cluster.", "Restart the cooper netties cluster.",
            "Restart Kubernetes cluster.", TERMS)
        self.assertEqual((fixes, false), (0, 1))

    def test_a_term_the_reference_has_elsewhere_is_false(self):
        # Review finding: the reference says Saoirse where "seer sha" was
        # heard; writing Siobhan there is wrong although the sentence also
        # names Siobhan.
        terms = ["Siobhan", "Saoirse"]
        fixes, false, changes = replacements(
            "Siobhan and Saoirse are presenting.", "Siobhan and seer sha are presenting.",
            "Siobhan and Siobhan are presenting.", terms)
        self.assertEqual((fixes, false), (0, 1))
        self.assertEqual(changes, [("seer sha", "siobhan", "FALSE")])
        fixes, false, _ = replacements(
            "Siobhan and Saoirse are presenting.", "Siobhan and seer sha are presenting.",
            "Siobhan and Saoirse are presenting.", terms)
        self.assertEqual((fixes, false), (1, 0))

    def test_a_fix_beside_another_misheard_word_is_a_correction(self):
        # Review finding: "nanospaces" stays wrong, but writing Kubernetes
        # over "kuba needs" is still a fix.
        fixes, false, changes = replacements(
            "Terraform manages the Kubernetes namespaces now.",
            "Terraform manages the Kuba Needs Nanospaces now.",
            "Terraform manages the Kubernetes Nanospaces now.", TERMS)
        self.assertEqual((fixes, false), (1, 0))
        self.assertEqual(changes, [("kuba needs", "kubernetes", "fix")])


if __name__ == "__main__":
    unittest.main()
