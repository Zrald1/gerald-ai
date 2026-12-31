FIX 2 remaining failures in tools/tests/test_desktop_focus.py — both are pure float precision on the fake clock:

- test_the_final_sleep_is_capped_to_the_remaining_budget: slept == [0.1, 0.04999999999999999] vs expected [0.1, 0.05]
- test_timeout_returns_false_after_the_budget: slept == [0.1, 0.1, 0.09999999999999998] vs expected [0.1, 0.1, 0.1]

The implementation is now correct (sleep capped to remaining budget); the assertions compare floats exactly. Fix the TEST: collect sleeps and compare element-wise with assertAlmostEqual (or round each recorded sleep to 6+ decimals before comparing). Keep the contract assertion (never sleeps past the budget; last sleep equals remaining) — don't weaken it to a count check. All 28 tests must pass.

Verify: cd tools && python -m unittest discover -s tests -p "test_desktop_focus.py" — report result.
