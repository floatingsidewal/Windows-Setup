---
status: active
updated: 2026-10-07
---

# PRD: Runnable Node runtime

## Execution Rules

1. Work one declared task at a time.
2. Read SYSTEM, FEATURE and DESIGN before implementation.
3. Confirm task dependencies before execution.
4. Verify acceptance before marking a task complete.
5. Record concise completion evidence under the owning task.

## Status

| Milestone | Status | Tasks |
|-----------|--------|-------|
| 1. Node and npm are actually usable | Complete | 1/1 |

## Milestone 1: Node and npm are actually usable

**Goal:** Package registration cannot masquerade as runtime readiness.
**Depends on:** None
**Governing decisions:** SYSTEM SYS-1, SYS-3

### Tasks

- [x] **1.1 Install one runtime owner and verify actual readiness**
  - Scope: Remove the base NVM resource, add the focused runtime check and
    repair script, wire bootstrap, document behavior, add isolated tests.
  - Files: `config/dev-config.winget`, `dotfiles/Ensure-Node.ps1`,
    `bootstrap.ps1`, `README.md`, `tests/Test-Node.ps1`
  - Depends on: None
  - Acceptance: A healthy runtime is unchanged; missing/old Node or broken
    npm repairs through LTS; installer or post-install probe failure stops;
    `-WhatIf` never installs; bootstrap checks on provision/resume but skips
    under `-SkipProvision`; no default NVM resource remains.
  - Verify: pwsh -NoProfile -File tests\Test-Node.ps1
  - verify: executable
  - Evidence: 2026-10-07 by tester: Copilot CLI ran Test-Node.ps1 on PowerShell 7 and Windows PowerShell 5.1 and all existing bootstrap-failure, long-path, PowerShell-storage and WSL-storage tests; all passed. Test-Clean.ps1 passed. A live LTS repair and user PATH restoration made Node, npm and the linked bstack5 command runnable in a fresh process using persistent PATH.
