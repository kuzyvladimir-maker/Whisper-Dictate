from __future__ import annotations

import json
import tempfile
import threading
import time
import unittest
from pathlib import Path

from cleaner import _SYSTEM_PROMPT, TextCleaner
from gemini_client import GeminiError, GeminiTextClient
from vocabulary import Vocabulary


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

    def test_original_prompt_example_passes_the_guard(self) -> None:
        raw, cleaned = _SYSTEM_PROMPT.split("Пример 1.\n")[1].splitlines()[:2]
        self.assertTrue(TextCleaner._sane(raw.removeprefix("Вход: <TRANSCRIPT>").removesuffix("</TRANSCRIPT>"),
                                          cleaned.removeprefix("Выход: ")))

    def test_clean_keeps_raw_when_early_negation_is_lost_or_moved(self) -> None:
        raw = "Не отправляй макет, а проверь смету. Затем запиши итог проверки в общий журнал."
        for reply in (
            raw.replace("Не отправляй", "Отправляй"),
            raw.replace("Не отправляй макет, а проверь", "Отправляй макет, а не проверь"),
        ):
            with self.subTest(reply=reply):
                self.assertEqual(cleaner_with(FakeGemini(reply)).clean(raw), (raw, None))

        safe = "Не отправляй макет. Проверь смету, затем запиши итог проверки в общий журнал!"
        self.assertEqual(cleaner_with(FakeGemini(safe)).clean(raw), (safe, "gemini"))

    def test_end_numbers_are_preserved_or_normalized(self) -> None:
        raw = "Согласуй договор с юристами и отправь отчет клиенту до 18:00."
        for wrong in ("Согласуй договор с юристами и отправь отчет клиенту.",
                      raw.replace("18:00", "19:00"), raw.replace("18:00", "18"),
                      raw.replace("18:00", "18:00 и 20:00")):
            self.assertFalse(TextCleaner._sane(raw, wrong))
        raw = "Назначь финальную встречу с командой в пять тридцать."
        self.assertTrue(TextCleaner._sane(raw, raw.replace("пять тридцать", "5:30")))
        raw = "Зафиксируй остаток в размере двести сорок пять."
        self.assertTrue(TextCleaner._sane(raw, raw.replace("двести сорок пять", "245")))
        self.assertFalse(TextCleaner._sane(raw, raw.replace("двести сорок пять", "240")))

    def test_equal_last_noun_cannot_mask_a_lost_sentence(self) -> None:
        prefix = "Проверь цены для нашего рынка и обнови таблицу."
        self.assertFalse(TextCleaner._sane(prefix + " Потом проверь цены для другого рынка и отправь таблицу.", prefix))

    def test_short_ending_and_negation_are_required(self) -> None:
        raw = "В конце встречи перечисли все пункты и скажи да."
        self.assertFalse(TextCleaner._sane(raw, raw.replace(" да", "")))
        raw = "В конце встречи не отправляй заметку заказчику сегодня."
        self.assertFalse(TextCleaner._sane(raw, raw.replace(" не ", " ")))

    def test_dictionary_equivalents_are_scoped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            source = Path(tmp) / "dictionary.txt"
            source.write_text("Facebook\nгит пуш = git push\n", encoding="utf-8")
            pairs = [("фейсбук", "Facebook"), ("гит пуш", "git push"), ("телеграм", "Telegram")]
            for spoken, written in pairs:
                with self.subTest(term=written):
                    raw = f"После согласования отправь готовый материал в {spoken}."
                    expected = raw.replace(spoken, written)
                    c = cleaner_with(FakeGemini(expected))
                    c.vocabulary = Vocabulary(source)
                    result = c.clean_detailed(raw)
                    self.assertEqual(result.text, raw if written == "Telegram" else expected)

    def test_parallel_cleanup_is_ordered_and_keeps_rejected_chunks(self) -> None:
        barrier = threading.Barrier(2)
        first = ("Проверь состояние тестовой сборки. " * 24).strip()
        second = "Не подтверждай заявку. " + ("Подтверди результат проверки сервиса. " * 23).strip()
        third = ("Запиши итог синтетического прогона. " * 24).strip()
        raw = "\n".join((first, second, third))
        first_started = threading.Event()

        class ScriptedClient(GeminiTextClient):
            def _post(self, model, key, body, timeout):
                user = json.loads(body)["contents"][0]["parts"][0]["text"]
                text = user.removeprefix("<TRANSCRIPT>").removesuffix("</TRANSCRIPT>").strip()
                if "сборки" in text or "сервиса" in text:
                    barrier.wait(0.7)
                if "сборки" in text:
                    first_started.set()
                    time.sleep(0.08)
                if "сервиса" in text:
                    first_started.wait(0.5)
                    result = text.replace("Не подтверждай", "Подтверждай")
                else:
                    result = text.replace("Проверь", "Проверь,").replace("Запиши", "Запиши,")
                return 200, {"candidates": [{"content": {"parts": [{"text": result}]}, "finishReason": "STOP"}]}

        client = ScriptedClient(["synthetic"])
        result = cleaner_with(client).clean_detailed(raw, parallel=True)
        self.assertEqual(result.status, "partial")
        self.assertEqual(result.text, "\n".join((first.replace("Проверь", "Проверь,"), second,
                                                       third.replace("Запиши", "Запиши,"))))

    def test_parallel_cleanup_uses_one_deadline(self) -> None:
        first = ("Проверь состояние тестовой сборки. " * 20).strip()
        second = ("Подтверди результат проверки сервиса. " * 20).strip()
        raw = first + "\n" + second
        release = threading.Event()

        class SlowChunk:
            def generate(self, system, text, models, deadline_seconds):
                if "сервиса" in text:
                    release.wait(2)
                return text.removeprefix("<TRANSCRIPT>").removesuffix("</TRANSCRIPT>").replace("Проверь", "Проверь,"), models[0]

        start = time.monotonic()
        try:
            result = cleaner_with(SlowChunk()).clean_detailed(raw, parallel=True, deadline=start + 0.2)
            elapsed = time.monotonic() - start
        finally:
            release.set()
        self.assertEqual(result.status, "partial")
        self.assertEqual(result.text, first.replace("Проверь", "Проверь,") + "\n" + second)
        self.assertGreaterEqual(elapsed, 0.19)
        self.assertLess(elapsed, 0.5)

    def test_meaningful_trailing_word_is_required(self) -> None:
        raw = "Перед публикацией сделай этот текст короче."
        self.assertFalse(TextCleaner._sane(raw, "Перед публикацией сделай этот текст."))


if __name__ == "__main__":
    unittest.main()
