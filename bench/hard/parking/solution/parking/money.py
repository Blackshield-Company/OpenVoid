"""Prices in cents."""

FIRST_HOUR = 300
FURTHER_HOUR = 200
DAY = 2000


def fee(minutes):
    """The price for a stay: per started hour, at most DAY per 24 hours."""
    if minutes <= 0:
        return 0
    days, rest = divmod(minutes, 24 * 60)
    hours = -(-rest // 60)
    price = 0 if hours == 0 else min(DAY, FIRST_HOUR + (hours - 1) * FURTHER_HOUR)
    return days * DAY + price
