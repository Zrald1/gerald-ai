FIX 2 failures in your new test files (run: flutter test test/subagent_manager_test.dart test/agent_core_tools_test.dart --concurrency=1):

1. test/agent_core_tools_test.dart:448 "the delegation tools are Dart-local, never canonical" — Expected 91, Actual 92. STALE ASSERT, fix the test: a parallel lane added `win_move_to_monitor` to the canonical catalog. Correct numbers now: kAgentToolCatalog total = 92 (91 canonical + app_open_path), canonical = 91. Update the assertion + its comment; keep the delegate_* exclusions intact.

2. test/subagent_manager_test.dart:442 "cancel with no ids cancels every live worker" — Expected 0 live, Actual 2 live. Reconcile against the REAL contract: read SubAgentManager.cancel's signature/docstring + the merged plan (Intermediate/subagent/plans/merged_gerald_subagents.md delegate_cancel shape). If cancel() is specified to require explicit ids (empty = no-op), fix the TEST to assert that contract (e.g. empty cancel leaves workers running; cancelling explicit ids works — already covered). If the contract says no-ids cancels all, the implementation is wrong — fix lib/agent/subagent/subagent_manager.dart instead (that file IS in your scope for this correction). Prefer whichever the plan text supports; note which side you changed in the report.

Verify: those 2 tests green + re-run the whole 6-file batch from your report to confirm no regression.
