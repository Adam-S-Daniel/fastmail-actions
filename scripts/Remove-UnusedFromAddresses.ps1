#!/usr/bin/env pwsh
<#
.SYNOPSIS
  Remove the account's "From" sending identities whose address appears in no
  message outside Junk and Trash, and that you have never sent from.

.DESCRIPTION
  An address counts as used when it appears, across the account's whole
  history, in any of these:
    - From, To, Cc, Bcc or X-Delivered-To of a message that is in at least one
      mailbox other than Junk and Trash;
    - From of a message in Sent (a message you sent from it).
  Every other identity is removed, except:
    - the report From and To addresses;
    - identities the server marks mayDelete false (it refuses to delete them);
    - wildcard identities (*@domain), which are not one address;
    - any address passed in -Keep.
  At most -MaxRemove identities are removed per run, in address order; the
  rest are listed in the report for a later run.

  PRIVACY: the report (addresses, reasons, scan totals) is emailed to the
  account, from the account, over JMAP EmailSubmission. It is NEVER printed or
  logged; stdout gets only a non-identifying confirmation.

  Follows -WhatIf conventions: with -WhatIf it reports what WOULD be removed
  and changes nothing.

  Auth: FASTMAIL_API_TOKEN. Report routing: FASTMAIL_REPORT_FROM /
  FASTMAIL_REPORT_TO (secrets) or -ReportFrom / -ReportTo.

.EXAMPLE
  ./Remove-UnusedFromAddresses.ps1 -WhatIf
  ./Remove-UnusedFromAddresses.ps1 -MaxRemove 25     # applies
  ./Remove-UnusedFromAddresses.ps1 -Keep new-alias@example.com -WhatIf
#>
[CmdletBinding(SupportsShouldProcess)]
param(
    [ValidateRange(1, 500)]
    [int]$MaxRemove = 25,

    # Addresses to keep even if unused, such as an alias given out that has
    # not received mail yet. Case-insensitive.
    [string[]]$Keep,

    [string]$ReportFrom,
    [string]$ReportTo,

    [string]$MockDir
)

Set-StrictMode -Version 2.0
$ErrorActionPreference = 'Stop'

if ($MockDir) { $env:FASTMAIL_MOCK_DIR = $MockDir }
Import-Module (Join-Path $PSScriptRoot 'FastmailJmap.psm1') -Force

$from = if ($ReportFrom) { $ReportFrom } elseif ($env:FASTMAIL_REPORT_FROM) { $env:FASTMAIL_REPORT_FROM } else { $null }
$to = if ($ReportTo) { $ReportTo } elseif ($env:FASTMAIL_REPORT_TO) { $env:FASTMAIL_REPORT_TO } else { $from }
# Required up front: the report From address is protected, so a run that does
# not know it could remove the address it needs to send its own report.
if (-not $from) { throw "no report From address: set FASTMAIL_REPORT_FROM (or -ReportFrom)." }

$token = Get-FastmailToken
$session = New-JmapSession -Token $token

$identities = Get-FastmailIdentities -Session $session
$mailboxes = Get-FastmailMailboxes -Session $session
$sentId = Get-SentMailboxId -Session $session -Mailboxes $mailboxes
$excludeIds = @(
    (Get-MailboxIdByRole -Session $session -Role 'junk' -Mailboxes $mailboxes),
    (Get-MailboxIdByRole -Session $session -Role 'trash' -Mailboxes $mailboxes)
) | Where-Object { $_ }

$fields = @('from', 'to', 'cc', 'bcc', (Get-DeliveredToProp))

# Every address on a message that lives somewhere other than Junk and Trash.
$mainFilter = if ($excludeIds) { @{ inMailboxOtherThan = @($excludeIds) } } else { $null }
$main = Get-MailAddressSet -Session $session -Filter $mainFilter -Fields $fields
if ($main.MessageCount -eq 0) {
    # An empty scan would make every identity look unused.
    throw "no messages outside Junk and Trash were found; refusing to remove anything."
}
$seen = [System.Collections.Generic.HashSet[string]]::new($main.Addresses)

# Every address you have sent from. Sent is outside Junk and Trash, so this is
# normally already covered; it is kept explicit because it is the rule.
$sentCount = 0
if ($sentId) {
    $sent = Get-MailAddressSet -Session $session -Filter @{ inMailbox = $sentId } -Fields @('from')
    $sentCount = $sent.MessageCount
    foreach ($a in $sent.Addresses) { [void]$seen.Add($a) }
}

# Addresses seen only in Junk/Trash, to say why each one goes.
$junkTrash = [System.Collections.Generic.HashSet[string]]::new()
$junkTrashCount = 0
foreach ($mbId in $excludeIds) {
    $jt = Get-MailAddressSet -Session $session -Filter @{ inMailbox = $mbId } -Fields $fields
    $junkTrashCount += $jt.MessageCount
    foreach ($a in $jt.Addresses) { [void]$junkTrash.Add($a) }
}

$keepAddrs = @($Keep | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
$protectedAddrs = @(@($from, $to) + $keepAddrs) | Where-Object { $_ }
$unused = @(Select-UnusedIdentity -Identities $identities -SeenAddresses $seen -ProtectedAddresses $protectedAddrs)
$now = @($unused | Select-Object -First $MaxRemove)
$deferred = @($unused | Select-Object -Skip $MaxRemove | ForEach-Object { $_.Address })

$reasons = @{}
$onlyJunkTrash = 0
foreach ($u in $unused) {
    $k = $u.Address.ToLowerInvariant()
    if ($junkTrash.Contains($k)) { $reasons[$k] = 'only in Junk/Trash'; $onlyJunkTrash++ }
    else { $reasons[$k] = 'in no message' }
}

$apply = $PSCmdlet.ShouldProcess("Fastmail account", "remove unused From identities")
$modeText = if ($apply) { 'applied' } else { 'dry run' }
$results = @(Remove-FastmailIdentity -Session $session -Identities $now -Apply:$apply)

$summary = @()
$summary += "scanned $($main.MessageCount) messages outside Junk and Trash, $sentCount in Sent, $junkTrashCount in Junk and Trash"
$summary += "$(@($identities).Count) From addresses on the account; $($unused.Count) unused ($onlyJunkTrash only in Junk/Trash, $($unused.Count - $onlyJunkTrash) in no message)"
$summary += "kept regardless: the report From/To addresses, undeletable identities, wildcard identities"
if ($keepAddrs.Count) { $summary += "kept on request: $($keepAddrs -join ', ')" }
$summary += "per-run cap: $MaxRemove"

$doneCount = @($results | Where-Object { $_.Status -in 'removed', 'would-remove' }).Count
$subject = if ($apply) {
    if ($doneCount) { "fastmail-actions: remove-unused-from-addresses - $doneCount removed" }
    else { "fastmail-actions: remove-unused-from-addresses (applied, nothing to remove)" }
} else {
    if ($doneCount) { "fastmail-actions: remove-unused-from-addresses (dry run) - $doneCount would be removed" }
    else { "fastmail-actions: remove-unused-from-addresses (dry run, nothing to remove)" }
}

$runUrl = if ($env:GITHUB_RUN_ID -and $env:GITHUB_SERVER_URL -and $env:GITHUB_REPOSITORY) {
    "$($env:GITHUB_SERVER_URL)/$($env:GITHUB_REPOSITORY)/actions/runs/$($env:GITHUB_RUN_ID)"
} else { $null }

$report = New-RemovalReport -Results $results -Reasons $reasons -Deferred $deferred -WhatIf:(-not $apply) `
    -Title 'fastmail-actions: remove-unused-from-addresses' -RunUrl $runUrl -SummaryLines $summary

Send-FastmailReport -Session $session -From $from -To $to `
    -Subject $subject -BodyText $report.Text -BodyHtml $report.Html `
    -Identities $identities -Mailboxes $mailboxes | Out-Null

Write-Host "remove-unused-from-addresses complete (mode: $modeText). Report emailed to the configured recipient."
$failTypes = @(Get-FailedResultType -Results $results)
if ($failTypes.Count -gt 0) {
    Write-Host "remove-unused-from-addresses: identity removals failed (error types: $($failTypes -join ', ')). Details are in the emailed report."
    exit 1
}
