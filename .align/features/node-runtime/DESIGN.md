# Design: Runnable Node runtime

The base `config\dev-config.winget` retains `OpenJS.NodeJS.LTS` and drops its
NVM package resource; the upstream reference is unchanged. Existing NVM is
not uninstalled. `dotfiles\Ensure-Node.ps1`, called by bootstrap after the
base configuration and before optional overlays, probes native node/npm
commands after refreshing process PATH. It also runs on resume, but not with
`-SkipProvision`.

If either version probe fails or Node is older than 20, report the reason,
then install LTS with WinGet's `--force` to repair stale package registrations.
Refresh PATH and probe again; an installer or probe failure throws. A healthy
runtime is not reinstalled. An installed standalone runtime under Program
Files can repair a missing user PATH entry; healthy runtime directories not
already in persistent PATH are added only through `ShouldProcess`.
`-WhatIf` never installs or writes PATH. Mocked tests
exercise readiness, repair, failure and no-mutation paths on PowerShell 5.1
and 7 without provisioning the host.
