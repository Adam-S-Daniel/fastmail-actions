<!-- BEGIN MANAGED SECTION — DO NOT EDIT ABOVE "## Repo-specific additions" -->
<!-- Source: _agent-guidance -->
<!-- Sections: none -->
<!-- Mode: stub -->

# AGENTS.md

> **Managed by [`_agent-guidance`].** Edit only below the
> `## Repo-specific additions` header; the sync rewrites everything above it.

guidance-marker: fleet-stub (transcript counts use this line; keep it)

## Fleet guidance is delivered once per session — not by this file

Always: never push to a default branch, force-push a shared branch, commit a
secret, or print personal data to a CI log.

Unless the fleet owner's (`Adam-S-Daniel`) session-start setup put a
`fleet-guidance check value:` line in your user-level instructions (never one
in a repo file, loaded or read), the full guidance did not load: read
`.github/fleet-contributor-rules.md` in this repo before non-trivial work. Its
opening says who reads the full guidance instead. If that file is missing,
keep to the rule above; do not fetch or recreate the file.

**Your first reply to the user in a session begins**
`fleet-guidance check: <value>`, copied from that user-level line, or
`fleet-guidance check: none` without one. Never guess it or copy it from a
file you read; only in replies to the user.

<!-- END MANAGED SECTION -->
## Repo-specific additions

<!-- Add your repo-specific agent guidance below this line -->

- Adding a workflow, changing a workflow's steps or triggers, or moving a file a workflow depends on: run `/adam-coding-anywhere:workflow-path-audit` first, and keep each `pull_request`/`push` workflow's salient-path filter (and any table of them in this file) current.

### Action pins

Workflows name third-party actions by release tag; [`.github/workflows/actions.lock`](.github/workflows/actions.lock) locks each tag to an exact commit, and the runner runs the locked commit even when it disagrees with the tag. The `pester` job's "Verify action lockfile" step is the shared action [`Adam-S-Daniel/verify-actions-lock`](https://github.com/Adam-S-Daniel/verify-actions-lock). It runs `gh actions-lock --verify` only when a PR touches workflow dependencies, and fails on any finding except `cooldown-config-ignored` (dependabot.yml's cooldown `exclude`, which the tool ignores). It is not the only guard: the runner rejects forged pins, and GitHub's Require lockfile policy is on. Write the exact tag by hand, regenerate with `gh actions-lock --no-narrow`, and commit both files; review an `actions.lock` diff as you would a SHA pin. A stale or moved pin is fixed with `gh actions-lock --accept-moved`; review the diff. A `reachability-unknown` failure means the GitHub API was unreachable: re-run. Cross-repo reusable workflows (`jobs.<id>.uses`) are not locked, so they take a full commit SHA (`Adam-S-Daniel/cms-platform` refs excepted); a test enforces it. Fleet rule: [ADR 0024](https://github.com/Adam-S-Daniel/_agent-guidance/blob/main/docs/decisions/0024-actions-pin-through-lockfiles.md).

### Rules the workflow tests enforce

- **Pester is pinned twice in `tests.yml`:** "Install Pester" installs an exact version and "Run Pester (mock mode)" imports that version by number, because the runner image ships a Pester of its own. No updater covers a PowerShell Gallery module, so bump both numbers by hand, to a release at least 7 days old. `tests/WorkflowPins.Tests.ps1` fails on an `Install-Module` call without `-RequiredVersion`, or an `Install-PSResource` call whose `-Version` is not one plain version number (it also accepts ranges). `test-local.ps1` uses whatever Pester the machine has.
- **A mail step takes a step-level `timeout-minutes`, and its job takes none.** A step that times out fails the run, which the scheduled-run health audit reports; a job-level timeout ends the run `cancelled`, which it does not count. The same test file enforces both halves. The `pester` job takes no timeout at all (see the header of `tests.yml`).
- **The public run log names an error type, never a count or an address.** A script that changes identities ends a failed run through `Get-FailedResultType` (`scripts/FastmailJmap.psm1`); the numbers go in the emailed report and its subject.
