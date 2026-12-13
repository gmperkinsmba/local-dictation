import unittest
from DictationText import format_text as render

class DictationTests(unittest.TestCase):
    def test_commands(self):
        self.assertEqual(render("Keep this. Meet at 2. What I really mean is, meet at 3."), "Keep this. Meet at 3.")
        self.assertEqual(render("Keep this. Meet at 2, what I really mean is meet at 3"), "Keep this. Meet at 3.")
        self.assertEqual(render("Keep this. Meet Dr. Lee at 2. Delete the last sentence. Here's what I really meant, call Jo."), "Keep this. Call Jo.")
        self.assertEqual(render("First. Second. Delete last sentence."), "First.")
        self.assertEqual(render("First. Delete the last sentence."), "")
        self.assertEqual(render("What I really mean is hello."), "What I really mean is hello.")
        self.assertEqual(render("Say literal what I really mean is."), "Say what I really mean is.")
        self.assertEqual(render("One. Two. What I really mean is three. What I really mean is four."), "One. Four.")

    def test_pause_before_correction(self):
        from DictationText import restore_pauses
        sample = "Keep this sentence, the meeting is on Monday. What I really mean is, the meeting is on Wednesday."
        words = [{"word": "sentence,", "end": 1.06}, {"word": "the", "start": 1.28}]
        self.assertEqual(render(restore_pauses(sample, words)), "Keep this sentence. The meeting is on Wednesday.")

    def test_lists(self):
        expected = "1. Bam\n2. Bam\n3. Bam"
        for s in ["numbered list, number 1, bam, 2, bam, 3, bam", "Numbered list: one, bam, two, bam, three, bam", "Numbered list. 1. bam, 2. bam, 3. bam", "Numbered list number one bam number two bam number three bam"]:
            self.assertEqual(render(s), expected)
        self.assertEqual(render("numbered list number one bam two bam three bam"), expected)
        self.assertEqual(render("Bullet points, pears, peaches, and grapes"), "• Pears\n• Peaches\n• Grapes")
        self.assertEqual(render("Numbered list, number one, buy 2 apples, number two, leave"), "1. Buy 2 apples\n2. Leave")
        self.assertEqual(render("Bullet points, call Jo, next bullet, send a note"), "• Call Jo\n• Send a note")
        self.assertEqual(render("Action items. Bullet list. Bullet point pay $3.50, bullet point check 42."), "Action items.\n• Pay $3.50\n• Check 42.")
        self.assertEqual(render("I need a numbered list of 3 items"), "I need a numbered list of 3 items.")

    def test_cleanup(self):
        self.assertEqual(render("um, we was gonna meet at 10:15"), "We were going to meet at 10:15.")
        self.assertEqual(render("uh, he don't have $15.25"), "He doesn’t have $15.25.")
        self.assertEqual(render("can you call Jo"), "Can you call Jo?")
        self.assertEqual(render("Does he have a copy?"), "Does he have a copy?")
        self.assertEqual(render("Meet at 10.30."), "Meet at 10:30.")
        self.assertEqual(render("we should of called"), "We should have called.")
        self.assertEqual(render("please please send this"), "Please send this.")
        self.assertEqual(render("call the team", final=False), "Call the team")
        self.assertEqual(render("say sea plus plus", {"sea plus plus":"C++","C++":"bad"}),"Say C++.")
        self.assertEqual(render("Keep. say sky", {"sky":"delete the last sentence"}),"Keep. Say delete the last sentence.")
