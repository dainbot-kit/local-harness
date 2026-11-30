# Test results

These numbers come from a real run on the Linux box, not from an earlier note.

**Date:** 30 November 2026, 12:19 PM AWST (Australia/Perth)  
**Host:** Linux, x86_64  
**Swift:** 6.4.1 (swift-6.4.1-RELEASE), target `x86_64-unknown-linux-gnu`  
**Python:** 3.13.5, packages from `requirements.txt` (`mcp==2.3.0`, `watchdog==6.0.0`)  
**Sandbox engine used by the Python tests:** bubblewrap 0.12.0  
**Model:** mocked OpenAI-compatible server (no live LLM)

## Swift unit tests — 6/6 passed

Command: `cd LocalHarnessApp && swift test`

```
Test Suite 'HarnessCoreTests' passed
	 Executed 6 tests, with 0 failures (0 unexpected)

Test Case 'HarnessCoreTests.testDecodesV2StateAndOrb' passed
Test Case 'HarnessCoreTests.testEnvExpansion' passed
Test Case 'HarnessCoreTests.testEventTimelineText' passed
Test Case 'HarnessCoreTests.testGlob' passed
Test Case 'HarnessCoreTests.testReadsAdapterManifest' passed
Test Case 'HarnessCoreTests.testToolSpecOpenAIShape' passed
```

Exit code: 0.

The macOS monitor UI, Accessibility, ScreenCaptureKit, and `sandbox-exec` are not compiled or run on Linux (there is no macOS SDK here). On Linux the `LocalHarness` executable is a small stub that tells you to use `harness-cli`.

## Python end-to-end tests — 16/16 passed

Command: `.venv/bin/python -m unittest discover -s tests -v`

```
test_01_adapters_discovered_and_core_only_stores ... ok
test_02_swift_exec_adapters ... ok
test_03_request_done_with_evidence ... ok
test_04_done_without_evidence_rejected ... ok
test_05_mac_operator_approval_via_api ... ok
test_06_mac_operator_refuses_unapproved_risky ... ok
test_07_deny_via_cli ... ok
test_08_writes_enforced ... ok
test_09_hot_load_and_unload ... ok
test_10_infra_error_retry_then_report ... ok
test_11_event_log_append_only ... ok
test_12_read_api ... ok
test_14_sandbox_run_diff_isolation_and_approved_promotion ... ok
test_15_ordered_step_timeline ... ok
test_16_swift_cli_reads_live_state ... ok
test_99_state_events_manifests_match_schema ... ok

Ran 16 tests in 9.047s
OK
```

Exit code: 0. No tests were skipped. The suite used the real Python core and adapters, a real MCP stdio server, the release builds of `goal-progress-adapter`, `mac-operator-adapter`, and `harness-cli`, and bubblewrap for the sandbox tests.

ResourceWarnings about unclosed files appeared in the log. They did not fail any test.
