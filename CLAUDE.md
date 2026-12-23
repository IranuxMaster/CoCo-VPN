@AGENTS.md

## Claude Code notes

- Project skills live in `.claude/skills/`: `add-qml-page` (a new page and its controller),
  `add-vpn-protocol` (a new container / protocol end to end), `webpack-api` (calling webpack.ir from
  the client). Use them instead of re-deriving the wiring from source.
- **Plan first.** For any change bigger than one file, or any roadmap / KNOWN_ISSUES item, run the
  `planner` subagent (`.claude/agents/planner.md`) before coding: "Use the planner agent to plan
  W1 (webpack sign-in)". It is read-only and returns slices of one PR each. Save the plan it returns
  as `docs/plans/<id>-<slug>.md` when the owner should review it, then implement one slice per PR.
- Prefer `docs/ai/CODE_MAP.md` and the Graphify report over grepping `client/ui/qml/` or reading
  `coreController.cpp`; both are large.
- The `graphify` skill (`pip install graphifyy && graphify install`) can query the graph locally;
  see `tools/graphify/README.md`.
- Builds need Qt 6.10, Conan and a platform toolchain, which a cloud session usually does not have.
  Do static checks (code map, script syntax with `bash -n`, QML review) and say what was not built.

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
