from .clock import minutes_between
from .ledger import Ledger
from .money import fee
from .tickets import Tickets, normalize


class GarageError(Exception):
    pass


class Garage:
    def __init__(self, spaces):
        self.spaces = spaces
        self.free = spaces
        self.inside = {}  # plate: (time of entry, has a season ticket)
        self.tickets = Tickets()
        self.ledger = Ledger()

    def enter(self, plate, now):
        if self.free == 0:
            raise GarageError("full")
        self.free -= 1
        plate = normalize(plate)
        if plate in self.inside:
            raise GarageError("this car is already inside")
        self.inside[plate] = (now, self.tickets.valid(plate, now))

    def leave(self, plate, now):
        """Returns the receipt, or None if nothing had to be paid."""
        plate = normalize(plate)
        if plate not in self.inside:
            raise GarageError("this car is not inside")
        entered, season = self.inside[plate]
        # A season ticket has to be valid at both ends of the stay.
        if season and self.tickets.valid(plate, now):
            price = 0
        else:
            price = self.price(entered, now)
        del self.inside[plate]
        self.free += 1
        if price == 0:
            return None
        return self.ledger.pay(plate, entered, now, price)

    def price(self, entered, now):
        price = fee(minutes_between(entered, now))
        if entered.date() != now.date():
            # Nobody pays less than a day for a night.
            price = max(price, fee(24 * 60 * (now.date() - entered.date()).days))
        return price

    def close_day(self):
        """In the evening the sign is set again from the cars that are inside."""
        self.free = self.spaces - len(self.inside)
