#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Discover which of a Fastmail account's own alias addresses are worth sending
  from, and add them as "From" identities.

.DESCRIPTION
  Three internal stages (pure, unit-tested functions in FastmailJmap.psm1):
    1. Every distinct X-Delivered-To address across all messages outside Junk
       and Trash, so an alias that only spam reaches is never added.
    2. Optionally (-RequireKnownCorrespondent) keep only aliases with a known
       correspondent (a sender you have also emailed), dropping one-way
       addresses. Off by default: every alias from stage 1 goes through.
    3. Drop any already set up as identities.
  Survivors are added via the same Identity/set call as Add-FromAddress.

  PRIVACY: the report (funnel counts, candidate addresses, correspondents,
  pre-existing identities, and mailbox scan totals) is emailed to the account,
  from the account, over JMAP EmailSubmission — it is NEVER printed or logged.
  stdout gets only a non-identifying confirmation.

  Follows -WhatIf conventions: with -WhatIf it reports what WOULD be added and
  makes no changes; without it, it makes the changes and reports what was added.

  Auth: FASTMAIL_API_TOKEN. Report routing: FASTMAIL_REPORT_FROM /
  FASTMAIL_REPORT_TO (secrets) or -ReportFrom / -ReportTo.

.EXAMPLE
  ./Add-ReceivedFromAddresses.ps1 -WhatIf
  ./Add-ReceivedFromAddresses.ps1            # applies
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [string]$Name,

    [int]$Max,

    # Only consider messages sent/received on or after this date. Defaults to
    # -SinceDays days before now (730 = ~2 years) so discovery reflects aliases
    # you have used recently rather than your entire history.
    [datetime]$MinDate,
    [int]$SinceDays = 730,

    # Stage 2. When set, an alias only qualifies if at least one person who
    # wrote to it is someone you have also sent mail to. Off by default (and so
    # on the schedule, which carries no inputs): every alias that has received
    # mail in the window is a candidate. The report still names the known
    # correspondents it found either way.
    [switch]$RequireKnownCorrespondent,

    [string]$ReportFrom,
    [string]$ReportTo,

    [string]$MockDir
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($MockDir) { $env:FASTMAIL_MOCK_DIR = $MockDir }
Import-Module (Join-Path $PSScriptRoot 'FastmailJmap.psm1') -Force

$token = Get-FastmailToken
$session = New-JmapSession -Token $token

$identities = Get-FastmailIdentities -Session $session
$existing = @($identities | ForEach-Object { $_.email })

$displayName = $Name
if (-not $PSBoundParameters.ContainsKey('Name')) {
    $named = $identities | Where-Object { (Test-HasKey $_ 'name') -and $_.name } | Select-Object -First 1
    if ($named) { $displayName = $named.name }
}

$mailboxes = Get-FastmailMailboxes -Session $session
$sentId = Get-SentMailboxId -Session $session -Mailboxes $mailboxes
# Junk and Trash are left out of stage 1: an alias that only spam reaches is
# not worth sending from (and remove-unused-from-addresses would delete it).
$excludeIds = @(
    (Get-MailboxIdByRole -Session $session -Role 'junk' -Mailboxes $mailboxes),
    (Get-MailboxIdByRole -Session $session -Role 'trash' -Mailboxes $mailboxes)
) | Where-Object { $_ }

# Date window: consider only messages on or after this instant (JMAP 'after'
# filters on receivedAt, which is the send time for Sent mail and the delivery
# time for received mail — "sent or received as appropriate").
$effectiveMinDate = if ($PSBoundParameters.ContainsKey('MinDate')) {
    $MinDate.ToUniversalTime()
} else {
    (Get-Date).ToUniversalTime().AddDays(-$SinceDays)
}
$afterStr = $effectiveMinDate.ToString("yyyy-MM-ddTHH:mm:ssZ")

# Stage 0: who you have written to (within the window).
$sentRecipients = @()
$sentCount = 0
if ($sentId) {
    $sentQ = Get-EmailId -Session $session -Filter @{ inMailbox = $sentId; after = $afterStr } -Max $null
    $sentCount = $sentQ.Ids.Count
    $sentEmails = Get-FastmailEmail -Session $session -Ids $sentQ.Ids -Properties 'to', 'cc', 'bcc'
    $sentRecipients = @(Get-SentRecipientAddress -Emails $sentEmails)
}

# Stages 1-3 (within the window).
$maxArg = if ($PSBoundParameters.ContainsKey('Max')) { $Max } else { $null }
$allFilter = @{ after = $afterStr }
if ($excludeIds) { $allFilter['inMailboxOtherThan'] = @($excludeIds) }
$allQ = Get-EmailId -Session $session -Filter $allFilter -Max $maxArg
$allEmails = @(Get-FastmailEmail -Session $session -Ids $allQ.Ids -Properties 'from', (Get-DeliveredToProp))
$deliveredMap = Get-DeliveredMap -Emails $allEmails

$distinct = @($deliveredMap.Keys)
$known = @(Select-KnownCorrespondent -DeliveredMap $deliveredMap -SentRecipients $sentRecipients)
# @(...) wraps the whole if: a branch that yields nothing would otherwise assign
# $null, and .Count on $null throws under StrictMode when the window is empty.
$qualified = @(if ($RequireKnownCorrespondent) { $known } else { $distinct | Sort-Object })
$new = @(Select-NewIdentity -Candidates $qualified -ExistingEmails $existing)

# All of this is personal data -> it goes into the emailed report, never stdout.
# Summary/funnel lines (shown near the top); candidate details (shown after the
# added list, per the report layout).
$summary = @()
$summary += "date window: messages on or after $($effectiveMinDate.ToString('yyyy-MM-dd')) (sent or received)"
$summary += "scanned $sentCount sent messages -> $($sentRecipients.Count) distinct recipients you have written to"
$summary += "scanned $($allEmails.Count) messages outside Junk and Trash"
$summary += "stage 1: $($distinct.Count) distinct X-Delivered-To addresses"
if ($RequireKnownCorrespondent) {
    $summary += "stage 2: $($known.Count) have a known correspondent (required)"
} else {
    $summary += "stage 2: known correspondent not required - all $($qualified.Count) kept ($($known.Count) have one)"
}
$summary += "stage 3: $($new.Count) are not already identities"
if ($allQ.Truncated) {
    $summary += "WARNING: scan capped at -Max=$Max messages; results are a sample, not exhaustive."
}

$candidates = @()
foreach ($a in $new) {
    $why = @($deliveredMap[$a] | Where-Object { $sentRecipients -contains $_ } | Select-Object -First 3)
    $reason = if ($why.Count) { "known correspondent: $($why -join ', ')" } else { 'no known correspondent' }
    $candidates += [pscustomobject]@{ Address = $a; Why = $reason }
}

$apply = $PSCmdlet.ShouldProcess("Fastmail account", "add discovered From identities")
$modeText = if ($apply) { 'applied' } else { 'dry run' }

if ($new.Count -gt 0) {
    $results = Add-FastmailIdentity -Session $session -Addresses $new -Name $displayName `
        -ExistingEmails $existing -Apply:$apply
} else {
    $results = @()
}

# Subject line: a run that changed something must be distinguishable from a
# nothing-to-do run in the inbox list, without opening it. The count is a plain
# number, not an address, so it stays out of the log either way.
$addedCount = @($results | Where-Object { $_.Status -in 'added', 'would-add' }).Count
# A run whose adds were all refused is not "nothing new": say so in the subject,
# which is the only part of the daily report read without opening it.
$failedCount = @($results | Where-Object { $_.Status -eq 'failed' }).Count
$subject = if ($apply) {
    if ($addedCount -and $failedCount) { "fastmail-actions: add-received-from-addresses - $addedCount added, $failedCount failed" }
    elseif ($addedCount) { "fastmail-actions: add-received-from-addresses - $addedCount added" }
    elseif ($failedCount) { "fastmail-actions: add-received-from-addresses - none added, $failedCount failed" }
    else { "fastmail-actions: add-received-from-addresses (applied, nothing new)" }
} else {
    if ($addedCount) { "fastmail-actions: add-received-from-addresses (dry run) - $addedCount would be added" }
    else { "fastmail-actions: add-received-from-addresses (dry run, nothing new)" }
}

$runUrl = if ($env:GITHUB_RUN_ID -and $env:GITHUB_SERVER_URL -and $env:GITHUB_REPOSITORY) {
    "$($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($env:GITHUB_RUN_ID)"
} else { $null }

$report = New-IdentityReport -Existing $existing -Results $results -WhatIf:(-not $apply) `
    -Title 'fastmail-actions: add-received-from-addresses' -RunUrl $runUrl `
    -SummaryLines $summary -CandidateDetails $candidates

$from = if ($ReportFrom) { $ReportFrom } elseif ($env:FASTMAIL_REPORT_FROM) { $env:FASTMAIL_REPORT_FROM } else { @($existing)[0] }
$to = if ($ReportTo) { $ReportTo } elseif ($env:FASTMAIL_REPORT_TO) { $env:FASTMAIL_REPORT_TO } else { $from }
if (-not $from) { throw "no report From address: set FASTMAIL_REPORT_FROM (or -ReportFrom)." }

Send-FastmailReport -Session $session -From $from -To $to `
    -Subject $subject -BodyText $report.Text -BodyHtml $report.Html `
    -Identities $identities -Mailboxes $mailboxes | Out-Null

Write-Host "add-received-from-addresses complete (mode: $modeText). Report emailed to the configured recipient."
$uniqueTypes = @(Get-FailedResultType -Results $results)
if ($uniqueTypes.Count -gt 0) {
    # A bare exit 1 after "complete" left scheduled failures undiagnosable
    # (issue 72). Log Fastmail's error types only: the address, the free-text
    # description and the number that failed (a funnel count) are mailbox data
    # and stay in the emailed report.
    Write-Host "add-received-from-addresses: identity adds failed (error types: $($uniqueTypes -join ', ')). Details are in the emailed report."
    # An account at its identity limit rejects every add with overQuota, on every
    # daily run, until identities are removed (remove-unused-from-addresses). That
    # is a standing condition, not a broken run: say so as a warning annotation
    # and keep the run green. Any other failure type still fails the run.
    if (@($uniqueTypes | Where-Object { $_ -ne 'overQuota' }).Count -eq 0) {
        Write-Host "::warning::The account is at its identity limit (overQuota); new From addresses cannot be added until unused identities are removed."
        exit 0
    }
    exit 1
}
