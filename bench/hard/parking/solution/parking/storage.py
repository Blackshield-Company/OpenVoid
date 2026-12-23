"""Saves a garage as JSON."""
import datetime
import json

from .garage import Garage
from .ledger import Receipt
from .tickets import SeasonTicket


def save(garage):
    return json.dumps({
        "spaces": garage.spaces,
        "inside": [[plate, entered.isoformat(), season] for plate, (entered, season) in garage.inside.items()],
        "tickets": [
            [ticket.plate, ticket.first_day.isoformat(), ticket.last_day.isoformat()]
            for tickets in garage.tickets.by_plate.values() for ticket in tickets
        ],
        "receipts": [[r.number, r.plate, r.entered.isoformat(), r.paid.isoformat(), r.cents] for r in garage.ledger.receipts],
    })


def load(text):
    data = json.loads(text)
    garage = Garage(data["spaces"])
    for plate, entered, season in data["inside"]:
        garage.inside[plate] = (datetime.datetime.fromisoformat(entered), season)
    garage.close_day()
    for plate, first, last in data["tickets"]:
        garage.tickets.add(SeasonTicket(plate, datetime.date.fromisoformat(first), datetime.date.fromisoformat(last)))
    for number, plate, entered, paid, cents in data["receipts"]:
        receipt = Receipt(number, plate, datetime.datetime.fromisoformat(entered), datetime.datetime.fromisoformat(paid), cents)
        garage.ledger.receipts.append(receipt)
    return garage
