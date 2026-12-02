from __future__ import annotations

import unittest

from cleaner import TextCleaner
from gemini_client import GeminiError


class FakeGemini:
    def __init__(self, reply: str | None = None, error: str | None = None) -> None:
        self.reply = reply
        self.error = error
        self.calls: list[list[str]] = []

    def generate(self, system: str, text: str, models: list[str], deadline_seconds: float):
        self.calls.append(models)
        if self.error:
            raise GeminiError(self.error)
        return self.reply, models[0]

    def warmup(self) -> None:
        pass


LONG = " ".join(["слово"] * 70)
MEDIUM = "ну вот короче нам надо проверить листинги на Walmart сегодня вечером"


def cleaner_with(fake: FakeGemini, **config) -> TextCleaner:
    c = TextCleaner({"cleanup_backend": "gemini", **config})
    c._gemini_client = lambda: fake
    return c


class CleanerTests(unittest.TestCase):
    def test_short_phrase_skips_cleanup_in_normal_mode(self) -> None:
        fake = FakeGemini("x")
        text, used = cleaner_with(fake).clean("Привет, как дела?")
        self.assertEqual((text, used), ("Привет, как дела?", None))
        self.assertEqual(fake.calls, [])

    def test_short_phrase_is_cleaned_in_code_mode(self) -> None:
        fake = FakeGemini("Открой `main.py`.")
        text, used = cleaner_with(fake, cleanup_mode="code").clean("открой main точка пай")
        self.assertEqual(used, "gemini")
        self.assertEqual(text, "Открой `main.py`.")

    def test_model_routing(self) -> None:
        fake = FakeGemini(MEDIUM)
        c = cleaner_with(fake)
        c.clean(MEDIUM)
        self.assertEqual(fake.calls[-1][0], "gemini-3.5-flash-lite")
        fake.reply = LONG
        c.clean(LONG)
        self.assertEqual(fake.calls[-1][0], "gemini-3.6-flash")
        c.mode = "email"
        fake.reply = MEDIUM
        c.clean(MEDIUM)
        self.assertEqual(fake.calls[-1][0], "gemini-3.6-flash")

    def test_gemini_failure_keeps_raw_text(self) -> None:
        fake = FakeGemini(error="deadline")
        text, used = cleaner_with(fake).clean(MEDIUM)
        self.assertEqual((text, used), (MEDIUM, None))

    def test_insane_output_is_rejected(self) -> None:
        fake = FakeGemini("Ок.")
        text, used = cleaner_with(fake).clean(MEDIUM)
        self.assertEqual((text, used), (MEDIUM, None))

    def test_tail_loss_is_rejected_even_with_sane_length(self) -> None:
        prefix = "Согласуй итоговый документ со всей командой перед пятничной встречей."
        raw = prefix + " Затем перечисли оплаты."
        result = cleaner_with(FakeGemini(prefix)).clean_detailed(raw)
        self.assertEqual((result.text, result.status), (raw, "rejected"))

    def test_repeated_earlier_words_cannot_replace_the_ending(self) -> None:
        prefix = "В конце проверь остатки. Потом обсуди открытые вопросы с командой."
        raw = prefix + " Перед публикацией проверь остатки."
        self.assertFalse(TextCleaner._sane(raw, prefix))

    def test_last_word_is_required_when_first_two_anchors_survive(self) -> None:
        raw = "После обсуждения с командой обнови название карточки и цену."
        self.assertFalse(TextCleaner._sane(raw, "После обсуждения с командой обнови название карточки."))

    def test_ending_accepts_punctuation_case_yo_and_inflections(self) -> None:
        raw = "Вчера мы говорили с командой о новых зелёных коробках."
        cleaned = "Вчера мы с командой обсуждали новые ЗЕЛЕНЫЕ коробки!"
        self.assertTrue(TextCleaner._sane(raw, cleaned))

    def test_ending_allows_local_and_unpunctuated_trailing_fillers(self) -> None:
        raw = "Ну, мы вчера, ну, поговорили о сроках финальной поставки, ну вот"
        cleaned = "Мы вчера поговорили о сроках финальной поставки."
        self.assertTrue(TextCleaner._sane(raw, cleaned))

    def test_meaningful_trailing_word_is_required(self) -> None:
        raw = "Перед публикацией сделай этот текст короче."
        self.assertFalse(TextCleaner._sane(raw, "Перед публикацией сделай этот текст."))


if __name__ == "__main__":
    unittest.main()
