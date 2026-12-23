"""Payments and reports."""


class Receipt:
    def __init__(self, number, plate, entered, paid, cents):
        self.number = number
        self.plate = plate
        self.entered = entered
        self.paid = paid
        self.cents = cents


class Ledger:
    def __init__(self):
        self.receipts = []

    def pay(self, plate, entered, now, cents):
        receipt = Receipt(self.next_number(now), plate, entered, now, cents)
        self.receipts.append(receipt)
        return receipt

    def next_number(self, now):
        """Year, month, day, and a counter for the day: 20261223-0001."""
        day = now.strftime("%Y%m%d")
        used = [int(r.number[9:]) for r in self.receipts if r.number.startswith(day + "-")]
        return "%s-%04d" % (day, max(used, default=0) + 1)

    def income(self, day):
        return sum(receipt.cents for receipt in self.receipts if receipt.paid.date() == day)

    def month(self, year, month):
        """Income per day, for days with income."""
        days = {}
        for receipt in self.receipts:
            if (receipt.paid.year, receipt.paid.month) == (year, month):
                day = receipt.paid.date()
                days[day] = days.get(day, 0) + receipt.cents
        return days
