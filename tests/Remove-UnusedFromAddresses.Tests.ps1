#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
  Remove-UnusedFromAddresses.ps1 and the module functions it adds, in mock
  mode against mocks/remove-unused/fixture.json (see its _comment). Unused
  there, in address order: nowhere@, spamonly@ (only in Junk), trashonly@
  (only in Trash). Verifies the report is EMAILED (mock outbox) and that no
  address or scan total reaches stdout.
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:Script = Join-Path $script:Root 'scripts/Remove-UnusedFromAddresses.ps1'
    $script:MockDir = Join-Path $script:Root 'mocks/remove-unused'
    Import-Module (Join-Path $script:Root 'scripts/FastmailJmap.psm1') -Force

    function Invoke-Remove {
        param([switch]$WhatIf, [int]$MaxRemove = 25, [string]$MockDir = $script:MockDir, [string[]]$Keep)
        $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ru-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
        $stdout = & pwsh -NoProfile -Command {
            param($ScriptPath, $MockDir, $Outbox, $DoWhatIf, $MaxRemove, $KeepList)
            $ErrorActionPreference = 'Stop'
            $env:FASTMAIL_MOCK_OUTBOX = $Outbox
            $env:FASTMAIL_REPORT_FROM = 'reports@example.net'
            $env:FASTMAIL_REPORT_TO = 'reports@example.net'
            $splat = @{ MockDir = $MockDir; MaxRemove = [int]$MaxRemove }
            if ($DoWhatIf -eq 'true') { $splat['WhatIf'] = $true }
            if ($KeepList) { $splat['Keep'] = @($KeepList -split ',') }
            try { & $ScriptPath @splat *>&1 | Out-String } catch { "ERROR: $($_.Exception.Message)" }
        } -args $script:Script, $MockDir, $outbox, ([string]$WhatIf.IsPresent).ToLower(), $MaxRemove, (@($Keep) -join ',')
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

Describe 'Get-MessageAddress' {
    It 'collects address objects and raw header values, lower case, once each' {
        $dto = Get-DeliveredToProp
        $emails = @(
            [pscustomobject]@{ from = @(@{ email = 'Bob@Example.com' }); cc = @(@{ email = 'x@example.net' }); $dto = @('Alias@Example.net') },
            [pscustomobject]@{ from = @(@{ email = 'bob@example.com' }); to = $null }
        )
        Get-MessageAddress -Emails $emails -Fields @('from', 'to', 'cc', $dto) |
            Should -Be @('alias@example.net', 'bob@example.com', 'x@example.net')
    }
}

Describe 'Select-UnusedIdentity' {
    It 'keeps seen, protected, undeletable and wildcard identities, case-insensitively' {
        $ids = @(
            @{ id = '1'; email = 'Seen@Example.net' },
            @{ id = '2'; email = 'reports@example.net' },
            @{ id = '3'; email = 'primary@example.net'; mayDelete = $false },
            @{ id = '4'; email = '*@example.net' },
            @{ id = '5'; email = 'zeta@example.net' },
            @{ id = '6'; email = 'alpha@example.net'; mayDelete = $true }
        )
        $r = @(Select-UnusedIdentity -Identities $ids -SeenAddresses @('seen@example.net') -ProtectedAddresses @('Reports@example.net'))
        @($r | ForEach-Object { $_.Address }) | Should -Be @('alpha@example.net', 'zeta@example.net')
        @($r | ForEach-Object { $_.Id }) | Should -Be @('6', '5')
    }
}

Describe 'Remove-FastmailIdentity (mock mode)' {
    BeforeAll {
        $env:FASTMAIL_MOCK_DIR = $script:MockDir
        $script:Session = New-JmapSession -Token 'mock-token'
    }
    AfterAll { Remove-Item Env:FASTMAIL_MOCK_DIR -ErrorAction SilentlyContinue }

    It 'reports would-remove without -Apply' {
        $r = @(Remove-FastmailIdentity -Session $script:Session -Identities @([pscustomobject]@{ Id = 'i6'; Address = 'nowhere@example.net' }))
        $r[0].Status | Should -Be 'would-remove'
    }

    It 'destroys with -Apply and reports a refusal as failed' {
        $r = @(Remove-FastmailIdentity -Session $script:Session -Apply -Identities @(
                [pscustomobject]@{ Id = 'i6'; Address = 'nowhere@example.net' },
                [pscustomobject]@{ Id = 'i1'; Address = 'adam@example.net' },
                [pscustomobject]@{ Id = 'gone'; Address = 'gone@example.net' }))
        $r[0].Status | Should -Be 'removed'
        $r[1].Status | Should -Be 'failed'
        $r[1].Detail | Should -Be 'forbidden'
        $r[2].Detail | Should -Be 'notFound'
    }
}

Describe 'Remove-UnusedFromAddresses.ps1 (mock mode)' {
    It 'dry run: emails the three unused addresses with reasons; nothing on stdout' {
        $res = Invoke-Remove -WhatIf
        $res.Subject | Should -Be 'fastmail-actions: remove-unused-from-addresses (dry run) - 3 would be removed'
        $res.ReportBody | Should -Match 'DRY RUN'
        $res.ReportBody | Should -Match 'nowhere@example\.net  \(in no message\)'
        $res.ReportBody | Should -Match 'spamonly@example\.net  \(only in Junk/Trash\)'
        $res.ReportBody | Should -Match 'trashonly@example\.net  \(only in Junk/Trash\)'
        $res.ReportBody | Should -Match '10 From addresses on the account; 3 unused \(2 only in Junk/Trash, 1 in no message\)'
        $res.ReportBody | Should -Match 'scanned 4 messages outside Junk and Trash, 1 in Sent, 3 in Junk and Trash'
        foreach ($kept in 'adam', 'reports', 'used', 'sentfrom', 'cconly', 'mixed') {
            $res.ReportBody | Should -Not -Match "(?i)\b$kept@example\.net"
        }
        $res.ReportBody | Should -Not -Match '\*@example\.net'
        $res.ReportHtml | Should -Match 'Would be removed'
        $res.Stdout | Should -Match 'Report emailed'
        $res.Stdout | Should -Not -Match '@example\.'
        $res.Stdout | Should -Not -Match 'scanned'
    }

    It 'applies at most MaxRemove, in address order, and lists the rest for later' {
        $res = Invoke-Remove -MaxRemove 2
        $res.Subject | Should -Be 'fastmail-actions: remove-unused-from-addresses - 2 removed'
        $res.ReportBody | Should -Match 'APPLIED'
        $res.ReportBody | Should -Match 'Removed \(2\):\n  - nowhere@example\.net[^\n]*\n  - spamonly@example\.net'
        $res.ReportBody | Should -Match 'Left for a later run by the per-run cap \(1\):\n  - trashonly@example\.net'
        $res.Stdout | Should -Not -Match '@example\.'
    }

    It 'keeps an address passed in -Keep, case-insensitively, and says so in the report' {
        $res = Invoke-Remove -Keep 'NoWhere@Example.net'
        $res.Subject | Should -Be 'fastmail-actions: remove-unused-from-addresses - 2 removed'
        $res.ReportBody | Should -Match 'Removed \(2\):\n  - spamonly@example\.net[^\n]*\n  - trashonly@example\.net'
        $res.ReportBody | Should -Match 'kept on request: NoWhere@Example\.net'
        $res.ReportBody | Should -Match '2 unused' -Because 'a kept address is not counted as unused'
        $res.ReportBody | Should -Not -Match '(?m)^  - nowhere@example\.net'
        $res.Stdout | Should -Not -Match '@example\.'
    }

    It 'refuses to remove anything when no message outside Junk and Trash is found' {
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ru-empty-{0}" -f ([guid]::NewGuid().ToString('N')))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Copy-Item (Join-Path $script:MockDir 'session.json') $dir
            $fx = Get-Content -Raw (Join-Path $script:MockDir 'fixture.json') | ConvertFrom-Json
            $fx.emails = @($fx.emails | Where-Object { $_._mailbox -in 'mb-junk', 'mb-trash' })
            $fx | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $dir 'fixture.json')
            $res = Invoke-Remove -MockDir $dir
            $res.Stdout | Should -Match 'refusing to remove anything'
            $res.Subject | Should -BeNullOrEmpty
        } finally { Remove-Item -Recurse -Force $dir }
    }

    It 'logs the error type and exits 1, never the address or a count, when a removal is refused' {
        # A copy of the fixture with one more unused identity, which the mock
        # server refuses to destroy ("refused-*").
        $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("ru-refused-{0}" -f ([guid]::NewGuid().ToString('N')))
        $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("ru-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
        New-Item -ItemType Directory -Path $dir | Out-Null
        try {
            Copy-Item (Join-Path $script:MockDir 'session.json') $dir
            $fx = Get-Content -Raw (Join-Path $script:MockDir 'fixture.json') | ConvertFrom-Json
            $fx.identities = @($fx.identities) + [pscustomobject]@{ id = 'i99'; email = 'refused-one@example.net'; name = 'Example User'; mayDelete = $true }
            $fx | ConvertTo-Json -Depth 20 | Set-Content (Join-Path $dir 'fixture.json')
            $out = & pwsh -NoProfile -Command {
                param($ScriptPath, $MockDir, $Outbox)
                $env:FASTMAIL_MOCK_OUTBOX = $Outbox
                $env:FASTMAIL_REPORT_FROM = 'reports@example.net'
                $env:FASTMAIL_REPORT_TO = 'reports@example.net'
                & $ScriptPath -MockDir $MockDir *>&1 | Out-String
                "EXIT=$LASTEXITCODE"
            } -args $script:Script, $dir, $outbox
            $text = ($out | Out-String)
            $text | Should -Match 'identity removals failed \(error types: forbidden\)'
            $text | Should -Match 'EXIT=1'
            $text | Should -Not -Match '\d+ identity removal'
            $text | Should -Not -Match '@example\.'
            # the address and the reason are in the emailed report, and only there
            $rec = Get-Content -Raw $outbox | ConvertFrom-Json
            $rec.subject | Should -Be 'fastmail-actions: remove-unused-from-addresses - 3 removed'
            $rec.body | Should -Match 'refused-one@example\.net'
        } finally { Remove-Item -Recurse -Force $dir, $outbox -ErrorAction SilentlyContinue }
    }
}
