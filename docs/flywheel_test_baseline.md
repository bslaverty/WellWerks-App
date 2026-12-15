# Flywheel test baseline comparison

Compared the detached pre-Flywheel commit `e345c5e` (build 310) with the
current Flywheel worktree (build 311), using the same Flutter SDK and
`flutter test --reporter json` in each worktree. The baseline had 397 passing
and 19 failing tests; the current worktree had 409 passing and 19 failing tests.
Comparing the failure names found none unique to either run. The original 11
Flywheel tests and one additional legacy active-job test
pass separately. This establishes equivalence for these test runs, not a proof
that the feature has no untested regressions.

## Failures present in both runs

- `drillout_cleanout_field_definitions_test.dart`: default operations log fields match build 191 shared configuration.
- `completions_calculators_build257_test.dart`: Build 257 shows Pump Rate Calculator above Gas Accum.
- `job_setup_build173_test.dart`: Build 215.1 production dashboard shows concrete flow-path equipment label.
- `operations_log_screen_test.dart`: cancelling a reading form returns without creating entry.
- `operator_profile_screen_test.dart`: operator profile saves name and initials locally.
- `rate_calculator_session_recovery_build206_test.dart`: Build 206 restores active timer session after leaving screen.
- `rate_calculator_session_recovery_build206_test.dart`: Build 206 opening another calculator reattaches active session.
- `rate_calculator_build169_test.dart`: Build 169 keypad always shows Calculate Rate after result/reset state.
- `rate_calculator_build169_test.dart`: Build 169 second calculation works without pressing RESET.
- `rate_calculator_build169_test.dart`: Build 241 rejects non-positive adjusted barrel change.
- `rate_calculator_build169_test.dart`: Build 241 allows lower ending gauge when fluid hauled is positive.
- `quick_round_build101_test.dart`: Tank gauges carry forward from the last hour that actually had gauge values.
- `widget_test.dart`: Home shows compact active job bar without duplicate card.
- `widget_test.dart`: Home no active job keeps compact bar hidden and modules visible.
- `widget_test.dart`: Build 171 Home keeps permanent module order for all workflows.
- `widget_test.dart`: Build 205 Completions menu uses workflow-first navigation.
- `widget_test.dart`: SandX is available in completions and renders on canvas.
- `widget_test.dart`: Quick round workflow builds and syncs production outputs.
- `widget_test.dart`: Production inventory supports baseline save and new day confirm.

Examples of baseline failures include an expected operations-log default field
set that omits `tankLevel`, an expected `Production ready` label that is absent
from the baseline dashboard, and a cancel-button tap outside the test viewport.
They were not changed or suppressed as part of this feature.