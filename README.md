# fastmail-actions

GitHub Actions that manage **Fastmail sending identities** ("From" addresses)
over the [JMAP](https://jmap.io/) API with a Fastmail API token. Run them from
the Actions tab (or `gh workflow run`) — no browser, no local setup.

They are the CI-side counterpart to the `fastmail-identities` skills in
[agentskills](https://github.com/Adam-S-Daniel/agentskills): those skills are now
thin wrappers that dispatch the workflows here.

| Workflow | What it does |
|---|---|
| **Add From address** (`add-from-address.yml`) | Add one or more given addresses as selectable From identities. |
| **Add received-from addresses** (`add-received-from-addresses.yml`) | Discover alias addresses of yours that have received mail outside Junk and Trash and add those. |
| **Remove unused From addresses** (`remove-unused-from-addresses.yml`) | Remove From identities whose address appears in no message outside Junk and Trash and that you have never sent from. Manual only. |
| **Send self-alert** (`send-self-alert.yml`) | Email a short alert to the account owner (see [Send self-alert](#send-self-alert)). |
| **Tests** (`tests.yml`) | Runs the Pester suite on Linux in mock mode (CI). |

## Privacy — the report is emailed, never logged

The report contains email addresses (yours and your correspondents') and other
personal data. **This repo is public, and so are its Actions run logs**, so the
workflows never print the report. Instead each run **emails the report to the
account, from the account**, over JMAP `EmailSubmission` (the same submission
capability used to add identities). The run log shows only a one-line
confirmation. Workflow inputs (addresses, display name) are read from the event
payload and `::add-mask::`ed, so they never appear in the log either.

You receive the results in your inbox; the public log and job metadata reveal
nothing about your discovered addresses, contacts, or mailbox.

**Note on the `add-from-address` input.** The one place a specific address you
choose is submitted is the `addresses` dispatch input of `add-from-address`.
GitHub does **not** render `workflow_dispatch` input values on the public run
page or expose them via the runs API (verified), and the run log is masked — so
this is not a public surface in practice. Still, treat any address you *type* as
your own to disclose; the `add-received-from-addresses` workflow takes no address
input at all (candidates come from the API and only ever reach the emailed
report), so it never puts an address on any GitHub surface. Set
`FASTMAIL_REPORT_TO` only to an address **you control** — the report contains
personal data.

## whatif (dry run) — the default

Both action workflows take a **`whatif`** boolean input, **default `true`**.

- **`whatif = true`** — makes no changes. Emails a report of the **pre-existing**
  From addresses and the ones that **would be added**.
- **`whatif = false`** — makes the changes, then emails a report of what was
  **already present** and what was **newly added**.

For `add-received-from-addresses`, the report's **subject line says whether
anything changed**, so a run that added addresses is tellable from a no-op run
without opening it:

```
fastmail-actions: add-received-from-addresses - 3 added
fastmail-actions: add-received-from-addresses - 3 added, 2 failed
fastmail-actions: add-received-from-addresses - none added, 2 failed
fastmail-actions: add-received-from-addresses (applied, nothing new)
fastmail-actions: add-received-from-addresses (dry run) - 3 would be added
fastmail-actions: add-received-from-addresses (dry run, nothing new)
```

A run whose adds Fastmail refused says so (`2 failed`), so it never reads as
"nothing new". The subject carries counts, never an address; the public run log
carries neither, only the error type.

## Setup — the `mail` environment and the `FASTMAIL_API_TOKEN` secret

The workflows read the token from the secret **`FASTMAIL_API_TOKEN`** of a
GitHub **environment** named `mail`, never from a repository-level secret.
You must create both once (this repo ships no token, and the value is never
committed):

1. In Fastmail: **Settings → Privacy & Security → Integrations → API tokens →
   New API token**, granting **both** of these scopes:
   - **Mail** (read-write) — to read your identities, Sent mailbox, and messages.
   - **Email Submission** — this is what backs the JMAP `submission` capability,
     which owns `Identity/get` and `Identity/set`. **Mail scope alone is not
     enough**: without Email Submission the API returns
     `403 … Disallowed capabilities … urn:ietf:params:jmap:submission`.
2. Create the environment and restrict it to the default branch: **Settings →
   Environments → New environment**, name `mail` (or open it, if a run of a
   mail workflow has already created it: GitHub creates a missing environment
   on first use, with no branch rule), then **Deployment branches and tags →
   Selected branches and tags → Add rule → `main`**.
3. Store the token as a secret of that environment — in the GitHub UI (on the
   environment's page, **Add environment secret**, name `FASTMAIL_API_TOKEN`),
   or with the CLI:

   ```sh
   gh secret set FASTMAIL_API_TOKEN --env mail --repo Adam-S-Daniel/fastmail-actions
   # paste the token when prompted (it is not echoed)
   ```

**Why an environment, and why there must be no repository-level copy.**
`workflow_dispatch` runs the workflow file of whatever branch the dispatcher
names, and a re-run uses the workflow file of the original run's commit. A
repository-level secret is handed to all of them, so an older copy of a
workflow on any branch would run with the token, whatever guard the current
copy has. An environment secret is handed only to a job that names the
environment, and only on a branch the environment allows. To check it is still
so:

```sh
gh secret list --repo Adam-S-Daniel/fastmail-actions             # no FASTMAIL_API_TOKEN here
gh secret list --env mail --repo Adam-S-Daniel/fastmail-actions  # FASTMAIL_API_TOKEN here
gh api repos/Adam-S-Daniel/fastmail-actions/environments/mail/deployment-branch-policies \
  --jq '[.branch_policies[].name]'                               # ["main"]
```

Use a tightly-scoped, rotatable token (Mail + Email Submission only). The scripts
read the token from the environment only and never print or log it.

### Report routing (where the email goes)

Two optional secrets control the report email; both default to an existing
identity if unset. Because they hold addresses, store them as **secrets** (masked
in logs), not as plaintext inputs or variables:

| Secret | Purpose | Default |
|---|---|---|
| `FASTMAIL_REPORT_FROM` | From address of the report email — **must be an existing sending identity** on the account | first existing identity |
| `FASTMAIL_REPORT_TO` | Where the report is delivered | same as From |

```sh
gh secret set FASTMAIL_REPORT_FROM --repo Adam-S-Daniel/fastmail-actions
gh secret set FASTMAIL_REPORT_TO   --repo Adam-S-Daniel/fastmail-actions
```

Bootstrap note: if you want reports sent from a brand-new address, add it first
(run `add-from-address` for that address), then set `FASTMAIL_REPORT_FROM` to it.

## Running a workflow

From the **Actions** tab, pick the workflow → **Run workflow**, fill in the
inputs, and leave **whatif** on for a preview first. **The result arrives as an
email** (to `FASTMAIL_REPORT_TO`), not in the run log. Or from the CLI:

```sh
# Preview which From addresses would be added
gh workflow run add-from-address.yml --repo Adam-S-Daniel/fastmail-actions \
  -f addresses="new-alias@example.com another@example.com" -f whatif=true

# Actually add them
gh workflow run add-from-address.yml --repo Adam-S-Daniel/fastmail-actions \
  -f addresses="new-alias@example.com" -f whatif=false

# Discover alias addresses worth sending from (preview, then apply)
gh workflow run add-received-from-addresses.yml --repo Adam-S-Daniel/fastmail-actions -f whatif=true
gh workflow run add-received-from-addresses.yml --repo Adam-S-Daniel/fastmail-actions -f whatif=false

# Same, but only aliases with a correspondent you have written to
gh workflow run add-received-from-addresses.yml --repo Adam-S-Daniel/fastmail-actions \
  -f require_known_correspondent=true -f whatif=true

# Remove unused From addresses (preview, then at most 25 per run)
gh workflow run remove-unused-from-addresses.yml --repo Adam-S-Daniel/fastmail-actions -f whatif=true
gh workflow run remove-unused-from-addresses.yml --repo Adam-S-Daniel/fastmail-actions -f whatif=false -f max_remove=25
```

### Inputs

`add-from-address.yml`

| Input | Required | Default | Notes |
|---|---|---|---|
| `addresses` | yes | — | Space- or comma-separated address(es). |
| `name` | no | — | Display name; defaults to an existing identity's name. |
| `whatif` | yes | `true` | Dry run. |

`add-received-from-addresses.yml`

| Input | Required | Default | Notes |
|---|---|---|---|
| `name` | no | — | Display name; defaults to an existing identity's name. |
| `max` | no | — | Scan only the newest N messages (quick sample). |
| `min_date` | no | 730 days ago | Only consider messages sent/received on or after this date (`YYYY-MM-DD`). |
| `require_known_correspondent` | no | `false` | Require a two-way correspondent before adding an alias (see below). |
| `whatif` | yes | `true` | Dry run. |

`remove-unused-from-addresses.yml`

| Input | Required | Default | Notes |
|---|---|---|---|
| `max_remove` | yes | `25` | Remove at most this many in one run (1-500); the report lists the rest for a later run. |
| `keep` | no | — | Space- or comma-separated addresses to keep even if unused (an alias you gave out that has had no mail yet). Masked in the log. |
| `whatif` | yes | `true` | Dry run. |

An address counts as used if it is in the From, To, Cc, Bcc or
`X-Delivered-To` of any message outside Junk and Trash, or in the From of a
message in Sent, across all history. The report From/To addresses, identities
Fastmail marks undeletable, wildcard identities and any `keep` address are always kept. The report
says whether each removed address was seen only in Junk/Trash or in no message.

#### `require_known_correspondent` — the two-way filter

Discovery walks three stages: every distinct `X-Delivered-To` address on mail
outside Junk and Trash in the date window → an optional correspondent filter → drop the ones that are already
identities.

The middle stage is what this input controls. With
`require_known_correspondent = true`, an alias only qualifies if at least one
person who wrote to it is someone **you have also sent mail to** — that drops
aliases you only ever receive on (newsletters, vendor notifications, signup
addresses). With it `false` — **the default, and what the daily scheduled run
uses** — every alias that received mail in the window is a candidate, so a
freshly used alias becomes a From address without waiting for you to have
written to that correspondent first.

The filter is off by default, not gone: the emailed report still names the known
correspondents behind each candidate (or says `no known correspondent`), so you
can see which ones the strict filter would have dropped.

## Send self-alert

`send-self-alert.yml` emails a short plain-text alert to the account owner, so a
scheduled task elsewhere can notify you without holding a Fastmail token. It
sends from `SELF_ALERT_FROM` to `SELF_ALERT_TO` over JMAP; the run log shows
only `self-alert sent`.

| Input | Required | Notes |
|---|---|---|
| `subject` | yes | Flattened to one line, trimmed, capped at 200 characters. |
| `body` | yes | Trimmed, capped at 4000 characters. |

An empty subject or body fails the run; nothing is sent.

Two more secrets of the `mail` environment, in addition to
`FASTMAIL_API_TOKEN`. The values are never committed, and `SELF_ALERT_FROM`
must already be a sending identity on the account (see `add-from-address`):

```sh
gh secret set SELF_ALERT_FROM --env mail --repo Adam-S-Daniel/fastmail-actions
gh secret set SELF_ALERT_TO   --env mail --repo Adam-S-Daniel/fastmail-actions
```

**Inputs are visible in a public repo's run.** This repo is public, so send only
fixed, non-sensitive text (for example `"Nightly backup failed"`); never put
addresses, tokens or other personal data in `subject` or `body`.

```sh
gh workflow run send-self-alert.yml --repo Adam-S-Daniel/fastmail-actions \
  -f subject="Nightly backup failed" -f body="The nightly backup task exited with an error."
```

**From a workflow in another repository,** dispatch it as a GitHub App that is
installed on this repository only, with "Actions: Read and write" and nothing
else (cms-platform's publish watchdog does this; its
`docs/CONSUMER-PROVISIONING.md` has the setup). GitHub has no permission for
"start this one workflow": that App can start or re-run every workflow here, on
any branch. Two fences keep it to sending this alert, both described under
[Security & privacy notes](#security--privacy-notes): the token lives in the
`mail` environment, and the two workflows that change the mail account refuse
anyone but the repository owner.

## Repository layout

```
.github/workflows/   one workflow per action, plus the Pester CI workflow
scripts/             PowerShell (pwsh) — cross-platform, run on ubuntu-latest
  FastmailJmap.psm1  shared JMAP transport + discovery logic + reporting
  Add-FromAddress.ps1
  Add-ReceivedFromAddresses.ps1
  Remove-UnusedFromAddresses.ps1
  Send-SelfAlert.ps1
tests/               Pester tests (*.Tests.ps1)
mocks/               fake JMAP account (session.json + fixture.json);
                     mocks/remove-unused/ is a second one for the removal workflow
act/                 secrets template for local `act` runs
```

Everything is PowerShell 7 (`pwsh`), cross-platform, and the workflows run on
`ubuntu-latest`.

## How the mock mode works

Setting the env var **`FASTMAIL_MOCK_DIR`** to a directory containing
`session.json` + `fixture.json` swaps the real HTTP transport for an in-memory
fake JMAP server (`Invoke-JmapMock` in `FastmailJmap.psm1`). Mock responses are
round-tripped through JSON, so their shape is identical to a real
`Invoke-RestMethod` result — the scripts cannot tell the difference. This is what
lets both Pester and `act` exercise the real scripts end-to-end without a token.

## Local testing

**Pester (fast — no Docker, no token):**

```sh
pwsh ./test-local.ps1        # or: make test
```

Runs the whole suite (pure discovery logic + mock-mode integration + the two
entry scripts) against the fixture in `mocks/`.

**act (runs the actual workflow YAML in Docker):**

`act` is worth it here because the scripts have a real mock mode. [act](https://github.com/nektos/act)
sets `ACT=true`, which the workflows use to turn on `FASTMAIL_MOCK_DIR`, so the
whole workflow — inputs, pwsh steps, reporting — runs end-to-end against the mock
JMAP fixture with **no Fastmail token**. `.actrc` wires the runner image and a
dummy secret file (`act/secrets.example`).

```sh
pwsh ./test-local.ps1 -Act                         # all workflows,  or: make act
pwsh ./test-local.ps1 -Act -Job add-from-address   # a single one
```

Requires Docker and `act`, pinned to [v0.2.89](https://github.com/nektos/act/releases/tag/v0.2.89)
(7-day cooling-off; unpinned installs adopt a new build same-day):

```sh
gh extension install nektos/gh-act --pin v0.2.89   # gh extension
winget install nektos.act --version 0.2.89          # Windows

# Linux/macOS: download the release binary and verify its checksum
gh release download v0.2.89 --repo nektos/act -p 'act_Linux_x86_64.tar.gz' -p checksums.txt
sha256sum -c --ignore-missing checksums.txt
```

(`brew install act` always installs the latest formula and can't pin a
version, so it's not listed here.)

## Security & privacy notes

- **No personal data in logs.** Reports are emailed, not printed. Dispatch inputs
  are read from the event payload (not string-interpolated into a `run:` block,
  which would echo them) and `::add-mask::`ed. API error messages are reduced to
  an HTTP status + JMAP error type, never a response body (which can quote an
  address).
- **Mock fixture uses only reserved `example.*` domains** — never a real address —
  so CI logs of the mock-mode tests reveal nothing.
- **Third-party actions are pinned through a lockfile.** Each step `uses:` names
  an exact release tag (never a branch or a floating major), and
  [`.github/workflows/actions.lock`](.github/workflows/actions.lock) locks that
  tag to a full commit SHA; the runner runs the locked commit even if someone
  repoints the tag upstream. The `pester` job's "Verify action lockfile" step runs
  `gh actions-lock --verify` and fails the build on a missing, stale or moved
  pin. Dependabot bumps the tag and its lockfile entry in one PR. Pins carry no
  trailing version comment. Cross-repo reusable workflows are not covered by
  the lockfile, so they keep a full commit SHA — except a reusable workflow from
  a repo this account owns: `scheduled-run-health.yml` calls
  `Adam-S-Daniel/cms-platform/...` at a release tag (`@vX.Y.Z`), and that tag is
  deliberate: it is the platform's release identity, moved in lockstep by its
  bump tooling. Do not "fix" it to a SHA.
- **The Fastmail token is handed only to the default branch.** It is a secret
  of the `mail` environment, which allows `main` only, and there is no
  repository-level copy (see [Setup](#setup--the-mail-environment-and-the-fastmail_api_token-secret)).
  A workflow started on another branch, or an older copy of one, gets no token.
- **Only the owner can run the workflows that change the mail account.**
  `add-from-address`, `add-received-from-addresses` and
  `remove-unused-from-addresses` begin with a step that
  fails the run unless it is the owner's own: a manual run the owner started
  AND whose current attempt the owner started, or a scheduled run on its first
  attempt (or re-run by the owner). It is the first step, before the checkout
  and before any step that reads a secret. A re-run keeps the original run's
  actor, event and inputs, so the step checks both who started the run and who
  started this attempt: nobody else can re-run one of the owner's runs, and the
  owner re-running a run that someone else dispatched is refused too.
  `send-self-alert` is deliberately open to the App described under
  [Send self-alert](#send-self-alert): it sends a short alert to the owner and
  changes nothing. A new job that reads a secret must name the environment and
  carry the guard, or be listed as open in `tests/WorkflowOwnerGuard.Tests.ps1`,
  or that test fails.
- The three mail workflows declare `permissions: contents: read`: their
  `GITHUB_TOKEN` cannot push, comment, or alter the repo.
  `dependabot-auto-merge` and `scheduled-run-health` hold write scopes for
  their own purpose and read no mail secret. An App that can dispatch
  workflows can make the current copies run early, and nothing more.
- **No stale branches.** A dispatcher chooses the branch, and the run uses that
  branch's copy of the workflow with that copy's `GITHUB_TOKEN` scopes. An old
  branch can carry an older `dependabot-auto-merge.yml` with a weaker merge
  gate than `main`'s. Delete a branch once its pull request is merged; the
  environment covers the mail token, not this.
- The session GET disallows redirects and refuses a non-HTTPS `apiUrl`, so the
  bearer token can't be forwarded to another host.
- The Pester CI runs on `pull_request`; enable **"require approval for all
  outside collaborators"** in Actions settings so fork PRs can't run unreviewed.
- Commits use the GitHub `…@users.noreply.github.com` identity — no real address
  in commit metadata.
- The token lives only in the `FASTMAIL_API_TOKEN` secret; report addresses in
  `FASTMAIL_REPORT_FROM` / `FASTMAIL_REPORT_TO` secrets (masked). None are echoed,
  logged, or committed.
