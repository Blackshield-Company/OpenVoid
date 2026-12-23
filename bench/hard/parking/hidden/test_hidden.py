import datetime
import unittest

from parking.garage import Garage, GarageError
from parking.storage import load, save
from parking.tickets import SeasonTicket


def at(text):
    return datetime.datetime.fromisoformat("2026-" + text)


def day(month, number):
    return datetime.date(2026, month, number)


class Hidden(unittest.TestCase):
    def test_1_night(self):
        garage = Garage(5)
        for start, end, cents in [("03-05 23:30", "03-06 00:30", 300), ("03-05 23:00", "03-06 00:30", 500), ("03-05 20:00", "03-06 08:00", 2000), ("03-05 23:00", "03-07 00:00", 2300)]:
            garage.enter("A", at(start))
            self.assertEqual(garage.leave("A", at(end)).cents, cents)

    def test_2_month(self):
        garage = Garage(5)
        garage.enter("A", at("03-31 22:00"))
        garage.enter("B", at("03-31 08:00"))
        garage.leave("B", at("03-31 08:30"))
        garage.leave("A", at("04-01 07:00"))
        self.assertEqual(garage.ledger.month(2026, 3), {day(3, 31): 300})
        self.assertEqual(garage.ledger.month(2026, 4), {day(4, 1): 1900})

    def test_3_last_day(self):
        garage = Garage(5)
        garage.tickets.add(SeasonTicket("A", day(3, 1), day(3, 31)))
        garage.enter("A", at("03-31 18:00"))
        self.assertIsNone(garage.leave("A", at("03-31 23:59:30")))
        garage.enter("A", at("03-31 23:00"))
        self.assertIsNotNone(garage.leave("A", at("04-01 00:00")))
        garage.enter("A", at("02-28 23:59"))
        self.assertIsNotNone(garage.leave("A", at("03-01 00:10")))

    def test_4_sign(self):
        garage = Garage(2)
        garage.enter("A", at("03-05 10:00"))
        with self.assertRaises(GarageError):
            garage.enter("a ", at("03-05 10:01"))
        self.assertEqual(garage.free, 1)
        garage.enter("B", at("03-05 10:02"))
        self.assertEqual(garage.free, 0)

    def test_5_restart(self):
        garage = Garage(5)
        garage.tickets.add(SeasonTicket("A", day(3, 1), day(3, 31)))
        garage.enter("A", at("03-05 10:00"))
        garage.enter("B", at("03-05 10:00"))
        garage.tickets.add(SeasonTicket("B", day(3, 5), day(3, 31)))  # bought when the car was inside
        again = load(save(load(save(garage))))
        self.assertEqual(again.free, 3)
        self.assertIsNone(again.leave("A", at("03-05 12:00")))
        self.assertEqual(again.leave("B", at("03-05 12:00")).cents, garage.leave("B", at("03-05 12:00")).cents)

    def test_6_numbers(self):
        garage = Garage(9)
        for plate in "ABCD":
            garage.enter(plate, at("03-05 10:00"))
        first = [garage.leave(plate, at("03-05 11:00")).number for plate in "AB"]
        garage = load(save(garage))
        numbers = first + [garage.leave("C", at("03-05 11:00")).number, garage.leave("D", at("03-05 11:01")).number]
        self.assertEqual(len(set(numbers)), 4)
        self.assertTrue(all(number.startswith("20260305-") for number in numbers), numbers)
        garage.enter("A", at("03-06 10:00"))
        self.assertTrue(garage.leave("A", at("03-06 11:00")).number.startswith("20260306-"))
