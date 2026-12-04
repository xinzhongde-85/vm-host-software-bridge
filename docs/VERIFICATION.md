# Verification status

## Historical host acceptance

The source machine has recorded successful end-to-end runs for:

- Abaqus Standard solve followed by Abaqus Python ODB extraction to the shared workspace.
- COMSOL 6.4 batch solve of the point-source model, with the solved MPH file returned to the shared workspace.
- Python task submit/status/log handling, stop handling, and an AppContainer network-denial smoke check.

These records apply to the original machine-specific deployment. They do not validate this parameterized repository copy.

## This repository copy

- The 12-file source package was copied without changing its contents; SHA-256 was checked file by file.
- A copy of the previously omitted offline MCP contract check was added under `tests/`.
- The configuration templates use generic example paths and host-only network documentation addresses.
- Clean-machine installation, offline test execution, deployment of this copy, license checkout, and new Abaqus/COMSOL end-to-end acceptance remain pending.
- The release candidate was pushed to the public repository `xinzhongde-85/vm-host-software-bridge` on 2026-12-04. The published commit is recorded in Git history.
- The current repository version uses MIT License. The earlier public Apache 2.0 commit remains available under its original license.

## Release checklist

1. Run the offline MCP contract check on the published files.
2. Review `SECURITY.md` and confirm that the host account's accessible files and license settings are appropriate for VM-submitted code.
3. Follow `docs/SETUP.md` in a disposable host/guest test environment and update any steps that do not work as written.
4. Complete a new Abaqus solve + ODB read and a COMSOL solve using fresh task directories.
5. The current public repository version is licensed under MIT; third-party commercial software remains separately licensed.
