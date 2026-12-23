import datetime
import unittest

from parking.garage import Garage, GarageError
from parking.money import fee
from parking.storage import load, save
from parking.tickets import SeasonTicket


def at(text):
    return datetime.datetime.fromisoformat("2026-" + text)


class ParkingTest(unittest.TestCase):
    def test_fee(self):
        self.assertEqual([fee(m) for m in (0, 1, 60, 61, 600, 1440, 1441)], [0, 300, 300, 500, 2000, 2000, 2300])

    def test_visit(self):
        garage = Garage(2)
        garage.enter("ab 123", at("03-05 10:00"))
        self.assertEqual(garage.free, 1)
        receipt = garage.leave("AB123", at("03-05 11:30"))
        self.assertEqual((receipt.cents, receipt.number[:9]), (500, "20260305-"))
        self.assertEqual(garage.free, 2)
        self.assertEqual(garage.ledger.month(2026, 3), {datetime.date(2026, 3, 5): 500})

    def test_errors(self):
        garage = Garage(1)
        garage.enter("A", at("03-05 10:00"))
        with self.assertRaises(GarageError):
            garage.enter("B", at("03-05 10:00"))
        with self.assertRaises(GarageError):
            garage.leave("B", at("03-05 10:00"))

    def test_season(self):
        garage = Garage(5)
        garage.tickets.add(SeasonTicket("A", datetime.date(2026, 3, 1), datetime.date(2026, 3, 31)))
        garage.enter("A", at("03-05 10:00"))
        self.assertIsNone(garage.leave("A", at("03-05 12:00")))

    def test_storage(self):
        garage = Garage(5)
        garage.enter("A", at("03-05 10:00"))
        garage.enter("B", at("03-05 10:00"))
        garage.leave("B", at("03-05 10:30"))
        again = load(save(garage))
        self.assertEqual((again.free, again.leave("A", at("03-05 10:30")).cents, again.ledger.income(datetime.date(2026, 3, 5))), (4, 300, 600))


if __name__ == "__main__":
    unittest.main()
