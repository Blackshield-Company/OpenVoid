"""Times are datetime objects without a time zone."""


def minutes_between(start, end):
    """Started minutes from start to end."""
    delta = end - start
    if delta.days < 0:
        raise ValueError("the end is before the start")
    return delta.seconds // 60 + (1 if delta.seconds % 60 else 0) + delta.days * 24 * 60


def stay(start, end):
    """Minutes to pay for. A stay over midnight is split at midnight."""
    if start.date() == end.date():
        return [(start.date(), minutes_between(start, end))]
    parts = []
    while start.date() < end.date():
        midnight = start.replace(hour=23, minute=59, second=59)
        parts.append((start.date(), minutes_between(start, midnight)))
        start = (midnight + (midnight - midnight.replace(second=58))).replace(hour=0)
    parts.append((start.date(), minutes_between(start, end)))
    return parts
