package tests

import "core:sys/posix"
import "core:testing"

import "../src/gateway"

@(test)
plans_are_read :: proc(t: ^testing.T) {
	plan, times, rest, ok := gateway.parse_plan("2h look at  the build")
	testing.expect(t, ok)
	testing.expect_value(t, plan.interval, 7200)
	testing.expect_value(t, times, "2h")
	testing.expect_value(t, rest, "look at  the build")
	plan, times, rest, ok = gateway.parse_plan("Mon,thu 8:05 hello")
	testing.expect(t, ok)
	testing.expect_value(t, times, "Mon,thu 8:05")
	testing.expect_value(t, rest, "hello")
	testing.expect_value(t, plan, gateway.Plan{hour = 8, minute = 5, days = {1 = true, 4 = true}})
	plan, _, _, ok = gateway.parse_plan("weekdays 23:59 x")
	testing.expect(t, ok)
	testing.expect_value(t, plan.days, [7]bool{1 ..= 5 = true})
	for bad in ([]string{
		"", "2h", "9m x", "31d x", "99999999999999999999h x", "8 x", "24:00 x", "8:5 x", "8:60 x", "-1:00 x", "8:30", "someday 8:30 x",
		"mon, 8:30 x", "mon x", ":30 x", "h x", "18446744073709551615h x", "307445734561825861m x",
	}) {
		_, _, _, ok = gateway.parse_plan(bad)
		testing.expectf(t, !ok, "accepted %q", bad)
	}
}

@(test)
next_times_are_right :: proc(t: ^testing.T) {
	at :: proc(day, hour, minute: i32) -> i64 { // in December 2026; the 1st is a Tuesday
		tm := posix.tm{tm_year = 126, tm_mon = 11, tm_mday = day, tm_hour = hour, tm_min = minute, tm_isdst = -1}
		return i64(posix.mktime(&tm))
	}
	next :: proc(line: string, now: i64) -> i64 {
		plan, _, _, _ := gateway.parse_plan(line)
		return gateway.next_time(plan, now)
	}
	testing.expect_value(t, next("1h x", at(1, 9, 0)), at(1, 10, 0))
	testing.expect_value(t, next("9:01 x", at(1, 9, 0)), at(1, 9, 1))
	testing.expect_value(t, next("9:00 x", at(1, 9, 0)), at(2, 9, 0))
	testing.expect_value(t, next("tue 8:00 x", at(1, 9, 0)), at(8, 8, 0))
	testing.expect_value(t, next("weekdays 8:00 x", at(4, 9, 0)), at(7, 8, 0))
	testing.expect_value(t, next("8:00 x", at(31, 9, 0)), at(32, 8, 0))
}
