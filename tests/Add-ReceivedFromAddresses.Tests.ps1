#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
  End-to-end tests of Add-ReceivedFromAddresses.ps1 in mock mode. The fixture is
  designed so exactly two aliases survive all three stages WITH
  -RequireKnownCorrespondent: alias1@example.net and alias4@example.net. Without
  it (the default, and what the schedule runs) the one-way alias2/alias3 survive
  too. Verifies the funnel + candidates + delta are EMAILED (captured to the mock
  outbox) and that no address/scan total leaks to stdout.
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Script = Join-Path $script:Root 'scripts/Add-ReceivedFromAddresses.ps1'
    $script:MockDir = Join-Path $script:Root 'mocks'

    function Invoke-Discover {
        # MinDate defaults to a very old date so all fixture messages are in scope.
        param([switch]$WhatIf, [string]$MinDate = '2000-01-01', [switch]$RequireKnownCorrespondent, [string]$MockDir = $script:MockDir)
        $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("od-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
        $stdout = & pwsh -NoProfile -Command {
            param($ScriptPath, $MockDir, $Outbox, $DoWhatIf, $MinDate, $RequireKnown)
            $ErrorActionPreference = 'Stop'
            $env:FASTMAIL_MOCK_OUTBOX = $Outbox
            $env:FASTMAIL_REPORT_FROM = 'reports@example.net'
            $env:FASTMAIL_REPORT_TO = 'reports@example.net'
            $splat = @{ MockDir = $MockDir; MinDate = [datetime]$MinDate }
            if ($DoWhatIf -eq 'true') { $splat['WhatIf'] = $true }
            if ($RequireKnown -eq 'true') { $splat['RequireKnownCorrespondent'] = $true }
            & $ScriptPath @splat *>&1 | Out-String
        } -args $script:Script, $MockDir, $outbox, ([string]$WhatIf.IsPresent).ToLower(), $MinDate, ([string]$RequireKnownCorrespondent.IsPresent).ToLower()
        $rec = if (Test-Path $outbox) { Get-Content -Raw $outbox | ConvertFrom-Json } else { $null }
        Remove-Item $outbox -ErrorAction SilentlyContinue
        return [pscustomobject]@{
            Stdout     = ($stdout | Out-String)
            Subject    = if ($rec) { $rec.subject } else { $null }
            ReportBody = if ($rec) { $rec.body } else { $null }
            ReportHtml = if ($rec) { $rec.html } else { $null }
        }
    }
}

Describe 'Add-ReceivedFromAddresses.ps1 (mock mode)' {
    It 'emails funnel counts, candidates, and delta; nothing sensitive on stdout' {
        # Default (what the schedule runs): no known-correspondent requirement,
        # so the one-way alias2/alias3 are candidates too. adam@example.net is
        # dropped by stage 3 because it is already an identity.
        $res = Invoke-Discover -WhatIf
        $res.ReportBody | Should -Match 'stage 1: 5 distinct'
        $res.ReportBody | Should -Match 'stage 2: known correspondent not required - all 5 kept \(3 have one\)'
        $res.ReportBody | Should -Match 'stage 3: 4 are not already identities'
        $res.ReportBody | Should -Match 'DRY RUN'
        foreach ($a in 'alias1', 'alias2', 'alias3', 'alias4') {
            $res.ReportBody | Should -Match "$a@example\.net"
        }
        # the report still says which candidates have a two-way correspondent
        $res.ReportBody | Should -Match 'known correspondent: bob@example\.com'
        $res.ReportBody | Should -Match 'no known correspondent'
        # scan totals and addresses must NOT be on stdout
        $res.Stdout | Should -Match 'Report emailed'
        $res.Stdout | Should -Not -Match '@example\.'
        $res.Stdout | Should -Not -Match 'scanned'
        $res.Stdout | Should -Not -Match 'stage '
    }

    It 'requires a known correspondent only when asked' {
        $res = Invoke-Discover -WhatIf -RequireKnownCorrespondent
        $res.ReportBody | Should -Match 'stage 1: 5 distinct'
        $res.ReportBody | Should -Match 'stage 2: 3 have a known correspondent \(required\)'
        $res.ReportBody | Should -Match 'stage 3: 2 are not already identities'
        $res.ReportBody | Should -Match 'alias1@example\.net'
        $res.ReportBody | Should -Match 'alias4@example\.net'
    }

    It 'emails an HTML report with the added list before the candidate table' {
        $res = Invoke-Discover -WhatIf
        $res.ReportHtml | Should -Match '<h2'
        $res.ReportHtml | Should -Match 'Candidate addresses'
        $res.ReportHtml | Should -Match 'alias1@example\.net'
        $res.ReportHtml.IndexOf('Would be added') | Should -BeLessThan $res.ReportHtml.IndexOf('Candidate addresses')
    }

    It 'does not propose already-existing or one-way aliases when the filter is on' {
        $res = Invoke-Discover -WhatIf -RequireKnownCorrespondent
        $res.ReportBody | Should -Not -Match 'alias2@example\.net'
        $res.ReportBody | Should -Not -Match 'alias3@example\.net'
    }

    It 'applied: emails a report with newly added aliases' {
        $res = Invoke-Discover
        $res.ReportBody | Should -Match 'APPLIED'
        $res.ReportBody | Should -Match 'alias1@example\.net'
        $res.ReportBody | Should -Match 'alias4@example\.net'
        $res.Stdout | Should -Not -Match '@example\.'
    }

    It 'says in the subject when aliases were added, and when none were' {
        # A run that changed something must be tellable from a no-op run in the
        # inbox list. A min-date past every fixture message yields no candidates.
        (Invoke-Discover).Subject | Should -Be 'fastmail-actions: add-received-from-addresses - 4 added'
        (Invoke-Discover -WhatIf).Subject |
            Should -Be 'fastmail-actions: add-received-from-addresses (dry run) - 4 would be added'
        (Invoke-Discover -MinDate '2030-01-01').Subject |
            Should -Be 'fastmail-actions: add-received-from-addresses (applied, nothing new)'
        (Invoke-Discover -WhatIf -MinDate '2030-01-01').Subject |
            Should -Be 'fastmail-actions: add-received-from-addresses (dry run, nothing new)'
    }

    It 'a min-date filter drops aliases only seen before it' {
        # e2/e5 are dated 2019; a 2023 cutoff removes them, so alias4 (only ever
        # seen via the 2019 message e5) is no longer a candidate.
        $res = Invoke-Discover -WhatIf -MinDate '2023-01-01'
        $res.ReportBody | Should -Match 'date window: messages on or after 2023-01-01'
        $res.ReportBody | Should -Match 'stage 1: 3 distinct'
        $res.ReportBody | Should -Match 'stage 3: 2 are not already identities'
        $res.ReportBody | Should -Match 'alias1@example\.net'
        $res.ReportBody | Should -Not -Match 'alias4@example\.net'
    }

    It 'never proposes an alias that only Junk or Trash mail reached' {
        # A copy of the fixture with Junk and Trash mailboxes: junkonly@ and
        # trashonly@ are reached only there, and alias1@ also gets a junk copy.
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("od-mock-{0}" -f ([guid]::NewGuid().ToString('N')))
        Copy-Item -Recurse $script:MockDir $dir
        try {
            $fx = Get-Content -Raw (Join-Path $dir 'fixture.json') | ConvertFrom-Json -AsHashtable
            $fx.mailboxes += @{ id = 'mb-junk'; role = 'junk'; name = 'Spam' }
            $fx.mailboxes += @{ id = 'mb-trash'; role = 'trash'; name = 'Trash' }
            $fx.emails += @{ id = 'j1'; _mailbox = 'mb-junk'; receivedAt = '2025-06-05T10:00:00Z'
                from = @(@{ name = 'Bob'; email = 'bob@example.com' })
                'header:X-Delivered-To:asText:all' = @('junkonly@example.net') }
            $fx.emails += @{ id = 't1'; _mailbox = 'mb-trash'; receivedAt = '2025-06-05T10:00:00Z'
                from = @(@{ name = 'Bob'; email = 'bob@example.com' })
                'header:X-Delivered-To:asText:all' = @('trashonly@example.net') }
            $fx.emails += @{ id = 'j2'; _mailbox = 'mb-junk'; receivedAt = '2025-06-06T10:00:00Z'
                from = @(@{ name = 'Spammer'; email = 'spam@spam.example' })
                'header:X-Delivered-To:asText:all' = @('alias1@example.net') }
            $fx | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $dir 'fixture.json')
            $res = Invoke-Discover -WhatIf -MockDir $dir
            $res.ReportBody | Should -Match 'scanned 7 messages outside Junk and Trash' -Because 'Sent and Inbox both count'
            $res.ReportBody | Should -Match 'stage 1: 5 distinct'
            $res.ReportBody | Should -Match 'alias1@example\.net' -Because 'it also gets mail outside Junk'
            $res.ReportBody | Should -Not -Match 'junkonly@example\.net'
            $res.ReportBody | Should -Not -Match 'trashonly@example\.net'
        } finally {
            Remove-Item -Recurse -Force $dir -ErrorAction SilentlyContinue
        }
    }

    It 'logs the error type, never the count or the address, when an add is rejected (issue 72)' {
        # A copy of the fixture with one alias the mock server rejects ("rejected-*").
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("od-mock-{0}" -f ([guid]::NewGuid().ToString('N')))
        Copy-Item -Recurse $script:MockDir $dir
        $fx = Get-Content -Raw (Join-Path $dir 'fixture.json') | ConvertFrom-Json -AsHashtable
        $fx.emails += @{ id = 'e9'; _mailbox = 'mb-inbox'; receivedAt = '2025-06-05T10:00:00Z'
            from = @(@{ name = 'Bob'; email = 'bob@example.com' })
            'header:X-Delivered-To:asText:all' = @('rejected-one@example.net') }
        $fx | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $dir 'fixture.json')
        $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("od-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
        $out = & pwsh -NoProfile -Command {
            param($ScriptPath, $MockDir, $Outbox)
            $env:FASTMAIL_MOCK_OUTBOX = $Outbox
            $env:FASTMAIL_REPORT_FROM = 'reports@example.net'
            $env:FASTMAIL_REPORT_TO = 'reports@example.net'
            & $ScriptPath -MockDir $MockDir -MinDate ([datetime]'2000-01-01') *>&1 | Out-String
        } -args $script:Script, $dir, $outbox
        Remove-Item -Recurse -Force $dir, $outbox -ErrorAction SilentlyContinue
        ($out | Out-String) | Should -Match 'identity adds failed \(error types: invalidProperties\)'
        ($out | Out-String) | Should -Not -Match '\d+ identity add'
        ($out | Out-String) | Should -Not -Match 'rejected-one'
        ($out | Out-String) | Should -Not -Match 'mock rejection'
    }

    Context 'exit code when adds fail (issue 72)' {
        BeforeAll {
            function Invoke-WithRejects {
                param([string[]]$Addresses)
                $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("od-mock-{0}" -f ([guid]::NewGuid().ToString('N')))
                Copy-Item -Recurse $script:MockDir $dir
                $fx = Get-Content -Raw (Join-Path $dir 'fixture.json') | ConvertFrom-Json -AsHashtable
                $n = 20
                foreach ($a in $Addresses) {
                    $fx.emails += @{ id = "e$n"; _mailbox = 'mb-inbox'; receivedAt = '2025-06-05T10:00:00Z'
                        from = @(@{ name = 'Bob'; email = 'bob@example.com' })
                        'header:X-Delivered-To:asText:all' = @($a) }
                    $n++
                }
                $fx | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $dir 'fixture.json')
                $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("od-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
                $out = & pwsh -NoProfile -Command {
                    param($ScriptPath, $MockDir, $Outbox)
                    $env:FASTMAIL_MOCK_OUTBOX = $Outbox
                    $env:FASTMAIL_REPORT_FROM = 'reports@example.net'
                    $env:FASTMAIL_REPORT_TO = 'reports@example.net'
                    & $ScriptPath -MockDir $MockDir -MinDate ([datetime]'2000-01-01') *>&1 | Out-String
                    "EXIT=$LASTEXITCODE"
                } -args $script:Script, $dir, $outbox
                $rec = if (Test-Path $outbox) { Get-Content -Raw $outbox | ConvertFrom-Json } else { $null }
                Remove-Item -Recurse -Force $dir, $outbox -ErrorAction SilentlyContinue
                return [pscustomobject]@{ Stdout = ($out | Out-String); Subject = if ($rec) { $rec.subject } else { $null } }
            }
        }

        It 'warns and exits 0 when every failure is overQuota' {
            $res = Invoke-WithRejects -Addresses 'overquota-one@example.net', 'overquota-two@example.net'
            $res.Stdout | Should -Match 'identity adds failed \(error types: overQuota\)'
            $res.Stdout | Should -Not -Match '\d+ identity add'
            $res.Stdout | Should -Match '::warning::'
            $res.Stdout | Should -Match 'EXIT=0'
            $res.Stdout | Should -Not -Match 'overquota-one'
            # the count belongs in the emailed subject, not the public log
            $res.Subject | Should -Match '4 added, 2 failed$'
        }

        It 'still exits 1 when a non-quota failure is mixed in' {
            $res = Invoke-WithRejects -Addresses 'overquota-one@example.net', 'rejected-one@example.net'
            $res.Stdout | Should -Match 'error types: invalidProperties, overQuota'
            $res.Stdout | Should -Match 'EXIT=1'
        }
    }
}
