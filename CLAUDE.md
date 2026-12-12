# CLAUDE.md

## CI fleet (self-hosted runners)

This repository's CI runs on the IranuxMaster home CI fleet. Its single source of truth is the repository
`IranuxMaster/ci-fleet`: read its `AGENTS.md` and `docs/USING-THE-FLEET.md` before changing any `runs-on`,
workflow trigger, cache or deploy step.

- Ask for capabilities, not machines: `runs-on: [self-hosted, linux, light]` for jobs under 5 minutes,
  `[self-hosted, linux, heavy]` for builds and tests. Windows (`[self-hosted, windows]`) only for what needs it.
  A public repository never uses home runners: `ubuntu-latest`.
- Prefer the templates `IranuxMaster/ci-fleet/.github/workflows/dotnet.yml@v1` and `node.yml@v1`.
- Every job: `timeout-minutes`, a `concurrency` group that cancels older PR runs, `paths:` filters.
- Never change a fleet machine, runner or label yourself, and never put a secret in a workflow or an issue.
- Need anything from the fleet (a tool, a database, a label, a secret by name, a test deploy, a fix)? Open an
  issue with the label `fleet-request`, in `IranuxMaster/ci-fleet` (form "Fleet request") or, if that repository
  is not attached to this project, in this repository (create the label if missing). The fleet answers there:
  within 1 hour for blocking requests in NZ waking hours, otherwise per ci-fleet docs/REQUESTS.md.
- At the start of each session, check this repository's open `fleet-request` issues and `from-fleet` PRs.

### Status for this repository

`IranuxMaster/CoCo-VPN` is **public**, so by the rule above its workflows stay on GitHub-hosted runners
(`ubuntu-*`, `windows-latest`, `macos-*`) and must not be moved to `[self-hosted, ...]` fleet labels while it
stays public. Note that `.github/workflows/deploy.yml` (inherited from upstream) still has Android jobs on
`runs-on: android-runner`, a self-hosted label that is not a fleet label; those jobs only run if a runner with that label is registered.
