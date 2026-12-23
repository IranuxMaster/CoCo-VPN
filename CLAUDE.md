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

Rule from the owner (2026-12-23): do not run GitHub Actions or runners directly on GitHub. All CI work (actions,
runners and anything related) goes through the CI Fleet project. This replaces the earlier note here that this
repository's workflows simply stay on GitHub-hosted runners.

- `IranuxMaster/CoCo-VPN` is **public**, and the fleet does not run public repositories on home runners. How the
  rule applies here is the fleet's decision, asked in the fleet request `IranuxMaster/ci-fleet#100`. Read its answer first.
- Until it is answered, do not edit workflows or any `runs-on`, do not register runners, and do not start or
  re-run a workflow. Need a build? Ask in that request.
- Check the triggers before you push: `.github/workflows/deploy.yml` starts a full multi-platform run on every push
  to any branch except `main`, and `windows-build.yml` starts on every push to `main`. Put `[skip ci]` in the
  message of the last commit of a push so that it starts no run.
- `deploy.yml` (inherited from upstream) sends its Android jobs to `android-runner`, which is not a fleet label.
