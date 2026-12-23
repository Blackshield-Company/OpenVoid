"""Season tickets."""
import datetime


class SeasonTicket:
    def __init__(self, plate, first_day, last_day):
        self.plate = normalize(plate)
        self.first_day = first_day
        self.last_day = last_day

    def covers(self, moment):
        start = datetime.datetime.combine(self.first_day, datetime.time())
        end = datetime.datetime.combine(self.last_day, datetime.time())
        return start <= moment <= end


class Tickets:
    def __init__(self):
        self.by_plate = {}

    def add(self, ticket):
        self.by_plate.setdefault(ticket.plate, []).append(ticket)

    def valid(self, plate, moment):
        return any(ticket.covers(moment) for ticket in self.by_plate.get(normalize(plate), []))


def normalize(plate):
    return "".join(plate.upper().split())
