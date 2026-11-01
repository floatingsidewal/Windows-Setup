# Feature: Runnable Node runtime

## Problem

WinGet package registration can report Node.js installed even when neither
Node nor npm runs. Installing standalone Node and NVM together can transfer
the runtime into a version-manager tree whose later absence breaks PATH.

## Requirements

1. The base setup installs standalone Node.js LTS without also installing NVM.
2. After provisioning and on resume, verify runnable Node 20+ and npm.
3. Leave a healthy runtime and all existing NVM versions alone. Repair an
   unhealthy runtime with the LTS installer and verify its result.
4. Respect `-WhatIf` and `-SkipProvision`; never report completion after an
   installer or runtime failure. No real installation occurs in tests.
