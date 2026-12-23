# Changelog

## 1.0.0 - 2026-12-23 - First public version

Fixes:

- -WhatIf on an already paused capacity resumed it. It now changes nothing, and resuming asks for confirmation.
- An error, timeout or interruption between pause and resume now prints how to resume and attempts it when possible.
- One failed status check no longer abandons a reset.
- The health check says how many models were not tested when -MaxModels is exceeded.
- Out-of-range -TimeoutMinutes and -MaxModels values are rejected.
