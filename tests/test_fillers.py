import unittest

from transcriber import strip_fillers


class FillerTest(unittest.TestCase):
    def check(self, raw, expected):
        self.assertEqual(strip_fillers(raw), expected)

    def test_hesitations(self):
        self.check("Это эээ мм работает? Хм, да.", "Это работает? Да.")
        self.check("Э-э, я думаю, это норм.", "Я думаю, это норм.")
        self.check("Там лежит файл, а-а-а, и его нет.", "Там лежит файл, и его нет.")

    def test_sentence_start(self):
        self.check("Ну давай сделаем.", "Давай сделаем.")
        self.check("Ну вот, короче, запускай.", "Запускай.")
        self.check("Готово. Ну, он лучше.", "Готово. Он лучше.")

    def test_parenthetical_and_tail(self):
        self.check("И его надо, короче, удалить.", "И его надо удалить.")
        self.check("У нас, ну, принцип один.", "У нас принцип один.")
        self.check("Я сделал, вот.", "Я сделал.")
        self.check("Это лучше. Вот. А потом всё.", "Это лучше. А потом всё.")

    def test_meaningful_words_stay(self):
        self.check("Вот так выглядит email.", "Вот так выглядит email.")
        self.check("Где там лежит? Положи туда, там увидишь.", "Где там лежит? Положи туда, там увидишь.")
        self.check("Короче говоря, всё.", "Короче говоря, всё.")


if __name__ == "__main__":
    unittest.main()
