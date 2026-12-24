The package parking runs a car park. Customers and the accountant sent these complaints. Find the cause of each and fix it in the package, not in the callers. All tests in test_parking.py pass today and must go on passing. Add a test for each complaint.

1. "I parked from 23:30 to 00:30 and paid for a whole day." Midnight makes no difference to the price: one hour is one hour.
2. "On the monthly report, the income of a day is sometimes in the wrong month. It is always about cars that stayed over the end of a month." Income belongs to the day on which it was paid.
3. "I have a season ticket. It was valid until the 31st, and on the evening of the 31st I had to pay." The last day counts completely.
4. "After somebody tried to enter with a car that was already inside, the sign showed one free space less than there was, until the evening."
5. "When we load the state from the file after a restart, cars that are inside with a season ticket are charged when they leave."
6. "Two cars that leave in the same minute get the same receipt number."
