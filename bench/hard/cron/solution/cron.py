import calendar
import datetime

MONTHS = {n: i + 1 for i, n in enumerate("jan feb mar apr may jun jul aug sep oct nov dec".split())}
DAYS = {n: i for i, n in enumerate("sun mon tue wed thu fri sat".split())}
FIELDS = [(0, 59, {}), (0, 23, {}), (1, 31, {}), (1, 12, MONTHS), (0, 7, DAYS)]
SHORT = {"@hourly": "0 * * * *", "@daily": "0 0 * * *", "@weekly": "0 0 * * 0", "@monthly": "0 0 1 * *", "@yearly": "0 0 1 1 *"}


def number(text, low, high, names):
    if text.lower() in names:
        return names[text.lower()]
    if not (text.isascii() and text.isdigit()) or not low <= int(text) <= high:
        raise ValueError(text)
    return int(text)


def field(text, low, high, names):
    result = set()
    for part in text.split(","):
        body, slash, step = part.partition("/")
        if slash:
            if not (step.isascii() and step.isdigit()) or int(step) == 0:
                raise ValueError(part)
        if body == "*":
            first, last = low, 6 if high == 7 else high
        else:
            a, dash, b = body.partition("-")
            first = number(a, low, high, names)
            last = number(b, low, high, names) if dash else (6 if high == 7 and first < 7 else high) if slash else first
            if dash and high == 7 and b.lower() == "sun":
                last = 7 if first > 0 else 0
            if last < first:
                raise ValueError(part)
        result.update(range(first, last + 1, int(step) if slash else 1))
    return result


def next_run(expression, after):
    texts = SHORT.get(expression.strip(), expression).split()
    if len(texts) != 5:
        raise ValueError(expression)
    minutes, hours, days, months, weekdays = [field(t, *f) for t, f in zip(texts, FIELDS)]
    weekdays = {d % 7 for d in weekdays}
    day_free, week_free = texts[2].startswith("*"), texts[4].startswith("*")
    start = after.replace(second=0, microsecond=0) + datetime.timedelta(minutes=1)
    year, month = start.year, start.month
    for _ in range(12 * 41):
        if year > 9999:
            return None
        if month in months:
            for day in range(1, calendar.monthrange(year, month)[1] + 1):
                date = datetime.date(year, month, day)
                if date < start.date():
                    continue
                in_month, in_week = day in days, date.isoweekday() % 7 in weekdays
                if not ((in_month or in_week) if not day_free and not week_free else (in_month and in_week)):
                    continue
                for hour in sorted(hours):
                    for minute in sorted(minutes):
                        moment = datetime.datetime(year, month, day, hour, minute)
                        if moment >= start:
                            return moment
        month += 1
        if month == 13:
            year, month = year + 1, 1
    return None
