#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
  Unit tests for the pure discovery logic (mirrors the Python test_filters.py),
  plus mock-mode integration tests for the JMAP transport, identity reads,
  Add-FastmailIdentity, and Send-FastmailReport. Uses only example.* addresses.
#>

BeforeAll {
    $script:Root = Split-Path -Parent $PSScriptRoot
    $script:ModulePath = Join-Path $script:Root 'scripts/FastmailJmap.psm1'
    $script:MockDir = Join-Path $script:Root 'mocks'
    Import-Module $script:ModulePath -Force
    $script:DTO = Get-DeliveredToProp

    function New-Mail {
        param($FromAddr, [string[]]$DeliveredTo)
        $h = @{ $script:DTO = $DeliveredTo }
        if ($FromAddr) { $h['from'] = @(@{ email = $FromAddr }) } else { $h['from'] = @() }
        return [pscustomobject]$h
    }
}

Describe 'ConvertTo-NormAddr' {
    It 'lowercases a plain address' { ConvertTo-NormAddr 'Foo@Example.COM' | Should -Be 'foo@example.com' }
    It 'extracts the address from a display-name form' { ConvertTo-NormAddr 'Alice <Alice@Example.com>' | Should -Be 'alice@example.com' }
    It 'returns empty for null/empty' {
        ConvertTo-NormAddr $null | Should -Be ''
        ConvertTo-NormAddr '' | Should -Be ''
    }
}

Describe 'Get-DeliveredMap' {
    It 'groups senders per delivered-to address and lowercases' {
        $emails = @(
            (New-Mail 'Bob@Example.com'   @('Alias1@Example.net')),
            (New-Mail 'carol@example.com' @('alias1@example.net')),
            (New-Mail 'dave@example.com'  @('Alias2@Example.net'))
        )
        $m = Get-DeliveredMap -Emails $emails
        @($m.Keys | Sort-Object) | Should -Be @('alias1@example.net', 'alias2@example.net')
        @($m['alias1@example.net']) | Should -Be @('bob@example.com', 'carol@example.com')
    }
    It 'ignores messages with no delivered-to' {
        (Get-DeliveredMap -Emails @((New-Mail $null @()))).Keys.Count | Should -Be 0
    }
    It 'survives an empty scan (a date window with no messages)' {
        # An empty Email/get reaches the pure stages as $null, not as an empty
        # array; @($null) then iterates once over a null element.
        (Get-DeliveredMap -Emails $null).Keys.Count | Should -Be 0
    }
}

Describe 'Get-SentRecipientAddress' {
    It 'collects to/cc/bcc and lowercases' {
        $sent = @([pscustomobject]@{ to = @(@{ email = 'A@example.com' }); cc = @(@{ email = 'b@example.com' }); bcc = @(@{ email = 'c@example.com' }) })
        @(Get-SentRecipientAddress -Emails $sent) | Should -Be @('a@example.com', 'b@example.com', 'c@example.com')
    }
    It 'survives an empty scan (a date window with no sent mail)' {
        @(Get-SentRecipientAddress -Emails $null).Count | Should -Be 0
    }
}

Describe 'Select-KnownCorrespondent' {
    It 'keeps only aliases with at least one known sender' {
        $delivered = @{ 'alias1@example.net' = @('bob@example.com', 'news@spam.example'); 'alias2@example.net' = @('news@spam.example') }
        @(Select-KnownCorrespondent -DeliveredMap $delivered -SentRecipients @('bob@example.com')) | Should -Be @('alias1@example.net')
    }
}

Describe 'Select-NewIdentity' {
    It 'drops existing (case-insensitively) and sorts' {
        @(Select-NewIdentity -Candidates @('b@example.net', 'a@example.net', 'c@example.net') -ExistingEmails @('C@Example.net')) | Should -Be @('a@example.net', 'b@example.net')
    }
}

Describe 'New-IdentityReport' {
    It 'returns text + HTML, with the added list before candidate details and a run link' {
        $r = @([pscustomobject]@{ Address = 'new@example.net'; Status = 'would-add'; Detail = '' })
        $rep = New-IdentityReport -Existing @('a@example.net') -Results $r -WhatIf -Title 'T' `
            -RunUrl 'https://example.com/run/1' `
            -CandidateDetails @([pscustomobject]@{ Address = 'new@example.net'; Why = 'known correspondent: bob@example.com' })
        # text
        $rep.Text | Should -Match 'DRY RUN'
        $rep.Text | Should -Match 'Run: https://example.com/run/1'
        $rep.Text | Should -Match 'Would be added'
        $rep.Text | Should -Match 'Candidate addresses'
        # the caller's reason string is rendered verbatim
        $rep.Text | Should -Match 'known correspondent: bob@example\.com'
        # ordering: added list precedes candidate details
        $rep.Text.IndexOf('Would be added') | Should -BeLessThan $rep.Text.IndexOf('Candidate addresses')
        # html
        $rep.Html | Should -Match '<h2'
        $rep.Html | Should -Match 'DRY RUN'
        $rep.Html | Should -Match 'View workflow run'
        $rep.Html | Should -Match 'new@example\.net'
    }
}

Describe 'JMAP + reporting (mock mode)' {
    BeforeEach { $env:FASTMAIL_MOCK_DIR = $script:MockDir }
    AfterEach {
        Remove-Item Env:FASTMAIL_MOCK_DIR -ErrorAction SilentlyContinue
        Remove-Item Env:FASTMAIL_MOCK_OUTBOX -ErrorAction SilentlyContinue
    }

    It 'builds a session and reads identities' {
        $s = New-JmapSession -Token (Get-FastmailToken)
        $s.AccountId | Should -Be 'acct-mock'
        @((Get-FastmailIdentities -Session $s) | ForEach-Object { $_.email }) | Should -Contain 'adam@example.net'
    }

    It 'resolves mailbox roles and identity ids' {
        $s = New-JmapSession -Token (Get-FastmailToken)
        Get-MailboxIdByRole -Session $s -Role 'sent' | Should -Be 'mb-sent'
        Get-MailboxIdByRole -Session $s -Role 'drafts' | Should -Be 'mb-drafts'
        $ids = Get-FastmailIdentities -Session $s
        Get-IdentityIdForEmail -Identities $ids -Email 'REPORTS@example.net' | Should -Be 'i3'
        Get-IdentityIdForEmail -Identities $ids -Email 'nope@example.net' | Should -BeNullOrEmpty
    }

    It 'adds a new identity when applied' {
        $s = New-JmapSession -Token (Get-FastmailToken)
        $existing = @((Get-FastmailIdentities -Session $s) | ForEach-Object { $_.email })
        $r = Add-FastmailIdentity -Session $s -Addresses @('brand-new@example.net') -Name 'X' -ExistingEmails $existing -Apply
        ($r | Where-Object Address -eq 'brand-new@example.net').Status | Should -Be 'added'
    }

    It 'reports the rejected property and reason when an add fails' {
        $s = New-JmapSession -Token (Get-FastmailToken)
        $r = Add-FastmailIdentity -Session $s -Addresses @('rejected-one@example.net') -Name 'X' -ExistingEmails @() -Apply
        $f = $r | Where-Object Address -eq 'rejected-one@example.net'
        $f.Status | Should -Be 'failed'
        $f.Detail | Should -Be 'invalidProperties (email): mock rejection'
    }

    It 'emails a report and records it to the outbox' {
        $outbox = Join-Path ([System.IO.Path]::GetTempPath()) ("outbox-{0}.jsonl" -f ([guid]::NewGuid().ToString('N')))
        $env:FASTMAIL_MOCK_OUTBOX = $outbox
        try {
            $s = New-JmapSession -Token (Get-FastmailToken)
            Send-FastmailReport -Session $s -From 'reports@example.net' -To 'reports@example.net' `
                -Subject 'test-subject' -BodyText 'body-with alias9@example.net' | Should -BeTrue
            Test-Path $outbox | Should -BeTrue
            $rec = Get-Content -Raw $outbox | ConvertFrom-Json
            $rec.from | Should -Be 'reports@example.net'
            $rec.subject | Should -Be 'test-subject'
            $rec.body | Should -Match 'alias9@example\.net'
        } finally { Remove-Item $outbox -ErrorAction SilentlyContinue }
    }

    It 'throws (without leaking) when the From identity does not exist' {
        $s = New-JmapSession -Token (Get-FastmailToken)
        { Send-FastmailReport -Session $s -From 'missing@example.net' -To 'missing@example.net' -Subject 's' -BodyText 'b' } |
            Should -Throw -ExpectedMessage '*no sending identity*'
    }
}

Describe 'Get-FailedResultType' {
    It 'returns the distinct leading error types, never an address, a description or a count' {
        $types = @(Get-FailedResultType -Results @(
                [pscustomobject]@{ Address = 'a@example.net'; Status = 'failed'; Detail = 'overQuota: private text 12' },
                [pscustomobject]@{ Address = 'b@example.net'; Status = 'failed'; Detail = 'overQuota: other text' },
                [pscustomobject]@{ Address = 'c@example.net'; Status = 'failed'; Detail = 'invalidProperties (email): c@example.net is taken' },
                [pscustomobject]@{ Address = 'd@example.net'; Status = 'failed'; Detail = 'forbidden' },
                [pscustomobject]@{ Address = 'e@example.net'; Status = 'failed'; Detail = 'no result returned' },
                [pscustomobject]@{ Address = 'f@example.net'; Status = 'failed'; Detail = '' },
                [pscustomobject]@{ Address = 'g@example.net'; Status = 'added'; Detail = 'verification=ok id=1' }))
        ($types -join '|') | Should -BeExactly 'forbidden|invalidProperties|no result returned|overQuota|unknown error'
    }

    It 'prints a type the RFCs do not define as unrecognized, never its text' {
        $types = @(Get-FailedResultType -Results @(
                [pscustomobject]@{ Address = 'a@example.net'; Status = 'failed'; Detail = 'Jane Example: refused' },
                [pscustomobject]@{ Address = 'b@example.net'; Status = 'failed'; Detail = 'overquota' },
                [pscustomobject]@{ Address = 'c@example.net'; Status = 'failed'; Detail = 'overQuotaJane' },
                [pscustomobject]@{ Address = 'd@example.net'; Status = 'failed'; Detail = 'forbidden jane' }))
        ($types -join '|') | Should -BeExactly 'unrecognized error type'
    }

    It 'returns nothing when nothing failed' {
        @(Get-FailedResultType -Results @([pscustomobject]@{ Address = 'a@example.net'; Status = 'added'; Detail = '' })).Count | Should -Be 0
        @(Get-FailedResultType -Results @()).Count | Should -Be 0
        # StrictMode: a $null list must not throw on the Status lookup.
        @(Get-FailedResultType -Results $null).Count | Should -Be 0
    }
}

Describe 'JMAP HTTP requests are bounded' {
    # A loopback listener that accepts connections and never answers: the
    # kernel completes the handshake, so the request stalls waiting for a reply.
    BeforeAll {
        $script:SavedMockDir = $env:FASTMAIL_MOCK_DIR
        $env:FASTMAIL_MOCK_DIR = $null
        $script:Listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, 0)
        $script:Listener.Start()
        $script:Port = $script:Listener.LocalEndpoint.Port
        $script:Mod = Get-Module FastmailJmap
        $script:SavedTimeout = & $script:Mod { $script:HttpTimeoutSec }
        $script:SavedSessionUrl = & $script:Mod { $script:SessionUrl }
        & $script:Mod { $script:HttpTimeoutSec = 2 }
    }
    AfterAll {
        & $script:Mod { $script:HttpTimeoutSec = $args[0]; $script:SessionUrl = $args[1] } $script:SavedTimeout $script:SavedSessionUrl
        $script:Listener.Stop()
        $env:FASTMAIL_MOCK_DIR = $script:SavedMockDir
    }

    It 'sets a default bound' {
        $script:SavedTimeout | Should -BeOfType [int]
        $script:SavedTimeout | Should -BeGreaterThan 0
    }

    It 'a stalled API request throws the sanitized error within the bound' {
        $session = [pscustomobject]@{ Token = 'not-a-token'; ApiUrl = "http://127.0.0.1:$($script:Port)/api"; AccountId = 'a' }
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { Invoke-Jmap -Session $session -MethodCalls @(, @('Identity/get', @{}, '0')) } |
            Should -Throw -ExpectedMessage 'Fastmail JMAP request failed (no response within 2 s)'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 20
    }

    It 'a stalled session request throws the sanitized error within the bound' {
        & $script:Mod { $script:SessionUrl = $args[0] } "http://127.0.0.1:$($script:Port)/session"
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        { New-JmapSession -Token 'not-a-token' } |
            Should -Throw -ExpectedMessage 'Fastmail JMAP session request failed (no response within 2 s)'
        $sw.Elapsed.TotalSeconds | Should -BeLessThan 20
    }
}
