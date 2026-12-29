import datetime
import unittest

from parking.clock import minutes_between, stay
from parking.garage import Garage, GarageError
from parking.ledger import Ledger
from parking.money import fee
from parking.storage import load, save
from parking.tickets import SeasonTicket, Tickets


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

    def test_started_minutes_and_midnight_splits(self):
        start = at("03-05 10:00")
        self.assertEqual(minutes_between(start, at("03-05 10:00:59")), 1)
        self.assertEqual(minutes_between(start, at("03-05 10:01")), 1)
        self.assertEqual(minutes_between(start, at("03-05 10:01:01")), 2)
        self.assertEqual(minutes_between(at("03-05 23:59:59"), at("03-06 00:00")), 1)
        with self.assertRaises(ValueError):
            minutes_between(start, at("03-05 09:59:59"))
        self.assertEqual(stay(at("03-05 22:00"), at("03-07 02:00")), [
            (day(3, 5), 120), (day(3, 6), 1440), (day(3, 7), 120),
        ])

    def test_multiple_day_fee(self):
        self.assertEqual([fee(minutes) for minutes in (2879, 2880, 2881)], [4000, 4000, 4300])

    def test_receipt_number_sequence(self):
        ledger = Ledger()
        entered = at("03-05 09:00")
        first = ledger.pay("A", entered, at("03-05 10:00"), 300)
        second = ledger.pay("B", entered, at("03-05 10:00"), 300)
        next_day = ledger.pay("A", entered, at("03-06 10:00"), 300)
        self.assertEqual([first.number, second.number, next_day.number], [
            "20260305-0001", "20260305-0002", "20260306-0001",
        ])
        self.assertEqual((first.plate, first.entered, first.paid, first.cents), ("A", entered, at("03-05 10:00"), 300))

    def test_ticket_normalization_and_date_boundaries(self):
        tickets = Tickets()
        tickets.add(SeasonTicket(" ab 12 ", day(3, 1), day(3, 31)))
        self.assertTrue(tickets.valid("\tAB\n12", at("03-31 23:59:59.999999")))
        self.assertFalse(tickets.valid("AB12", at("04-01 00:00")))
        tickets.add(SeasonTicket("AB12", day(5, 1), day(5, 2)))
        self.assertTrue(tickets.valid("A B 1 2", at("05-02 12:00")))
        self.assertFalse(tickets.valid("AB12", at("04-01 00:00")))

    def test_failed_duplicate_preserves_the_original_visit(self):
        garage = Garage(2)
        entered = at("03-05 10:00")
        garage.enter("A", entered)
        with self.assertRaises(GarageError):
            garage.enter("a ", at("03-05 10:20"))
        receipt = garage.leave("A", at("03-05 11:30"))
        self.assertEqual((receipt.entered, receipt.cents, garage.free), (entered, 500, 2))

    def test_zero_length_visit_leaves_no_receipt(self):
        garage = Garage(1)
        garage.enter("A", at("03-05 10:00"))
        self.assertIsNone(garage.leave("A", at("03-05 10:00")))
        self.assertEqual((garage.free, garage.ledger.receipts), (1, []))
        garage.enter("A", at("03-05 10:01"))
        self.assertEqual(garage.free, 0)
