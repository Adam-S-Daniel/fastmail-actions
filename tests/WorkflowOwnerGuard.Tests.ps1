#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0.0' }
<#
  Owner-guard tests for this repo's own workflows. A GitHub App holds
  "Actions: write" on this repository so other repositories can dispatch
  send-self-alert.yml, and that permission can start or re-run any workflow
  here, on any branch. Two fences, both locked here:

  1. Every job that reads a repository secret names the `mail` environment.
     The Fastmail token lives only there, and only the default branch may use
     that environment, so an older copy of a workflow on another branch gets
     no token. (The environment's branch rule and the absence of a
     repository-level token are repository SETTINGS; the README says how to
     check them. This test covers what a commit can show.)
  2. Every such job begins with the owner guard, except the ones listed in
     $OpenToDispatchers. A new job that reads a secret is fenced by default:
     this test fails until it carries the guard or is listed as open on
     purpose.

  One job is outside both fences: agent-checks.yml/agent-checks, delivered by
  _agent-guidance's sync, reads PRIVACY_DENYLIST on every pull request. It is
  exempt only while that is the only secret it reads, read in one step's env,
  and it names no environment (so the Fastmail token is out of its reach).

  Workflow YAML is parsed with powershell-yaml. CI installs it; locally the
  tests skip when it is missing.
#>

BeforeDiscovery {
    $script:YamlMissing = -not (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue)
    if ($script:YamlMissing -and (Get-Module -ListAvailable powershell-yaml)) {
        Import-Module powershell-yaml
        $script:YamlMissing = $false
    }
    if ($script:YamlMissing -and $env:CI) {
        throw 'powershell-yaml is required in CI (Install-Module powershell-yaml)'
    }

    # Jobs another repository's App is MEANT to start. It sends a short fixed
    # alert to the owner and changes nothing in the mail account.
    $script:OpenToDispatchers = @('send-self-alert.yml/send-self-alert')

    # Any way a workflow can read a secret other than the built-in token:
    # secrets.NAME, secrets['NAME'] (with or without ${{ }}, as a bare `if:`
    # allows), the whole context passed to a function (toJSON(secrets)), or a
    # reusable-workflow job's `secrets: inherit`. It errs toward "reads one":
    # a false hit only forces a job to be fenced or listed as open.
    function Test-ReadsSecret([string]$Json) {
        # Context names are case-insensitive in an expression (Secrets.X reads
        # the secret too); only the exact built-in token name is exempt.
        $rest = $Json -creplace 'secrets\.GITHUB_TOKEN\b', ''
        return [bool]([regex]::IsMatch($rest, '(?i)\bsecrets\s*(\.|\[|\))') -or
            [regex]::IsMatch($rest, '(?i)"secrets"\s*:\s*"inherit"'))
    }

    # True only for the one synced job above, and only in the shape described
    # there. It uses the parsed job: the denylist read is removed from a copy,
    # and any other secret read left over ends the exemption.
    function Test-IsDenylistOnly([string]$Key, $Job) {
        if ($Key -cne 'agent-checks.yml/agent-checks') { return $false }
        foreach ($k in 'environment', 'container', 'services', 'uses', 'env') {
            if ($Job.ContainsKey($k)) { return $false }
        }
        $copy = $Job | ConvertTo-Json -Depth 20 | ConvertFrom-Json -AsHashtable
        $reads = 0
        foreach ($step in $copy['steps']) {
            if ($step.ContainsKey('env') -and $step['env'].ContainsKey('PRIVACY_DENYLIST') -and
                $step['env']['PRIVACY_DENYLIST'] -ceq '${{ secrets.PRIVACY_DENYLIST }}') {
                $step['env'].Remove('PRIVACY_DENYLIST')
                $reads++
            }
        }
        return ($reads -eq 1) -and -not (Test-ReadsSecret ($copy | ConvertTo-Json -Depth 20))
    }

    $script:SecretJobs = @()
    $script:OutsideJobs = @()
    $script:JobCount = 0
    $script:ExemptionCases = @()
    if (-not $script:YamlMissing) {
        $root = Split-Path -Parent $PSScriptRoot
        # Each case changes one thing about the real job; only the first keeps
        # the exemption. Built here because the helpers exist at discovery.
        $agentChecks = Get-Content -Raw (Join-Path $root '.github/workflows/agent-checks.yml')
        $cases = @(
            @{ Name = 'as delivered'; Expected = $true; Key = 'agent-checks.yml/agent-checks'; Edit = {} }
            @{ Name = 'another job'; Expected = $false; Key = 'other.yml/agent-checks'; Edit = {} }
            @{ Name = 'a second secret in a step'; Expected = $false; Key = 'agent-checks.yml/agent-checks'
                Edit = { param($j) @($j['steps'])[-1]['env']['T'] = '${{ secrets.FASTMAIL_API_TOKEN }}' } }
            @{ Name = 'the mail environment'; Expected = $false; Key = 'agent-checks.yml/agent-checks'
                Edit = { param($j) $j['environment'] = 'mail' } }
            @{ Name = 'job-level env'; Expected = $false; Key = 'agent-checks.yml/agent-checks'
                Edit = { param($j) $j['env'] = @{ X = 'y' } } }
            @{ Name = 'the whole secrets context'; Expected = $false; Key = 'agent-checks.yml/agent-checks'
                Edit = { param($j) @($j['steps'])[-1]['env']['T'] = '${{ toJSON(secrets) }}' } }
        )
        foreach ($c in $cases) {
            $j = (ConvertFrom-Yaml $agentChecks)['jobs']['agent-checks']
            & $c.Edit $j
            $script:ExemptionCases += @{ Name = $c.Name; Expected = $c.Expected; Actual = (Test-IsDenylistOnly $c.Key $j) }
        }
        foreach ($f in Get-ChildItem (Join-Path $root '.github/workflows') -File |
                Where-Object { $_.Extension -cin '.yml', '.yaml' }) {
            $wf = ConvertFrom-Yaml (Get-Content -Raw $f.FullName)
            # Everything that is not a job (workflow-level env, defaults,
            # run-name, concurrency): a secret read there reaches every job.
            $rest = @{}
            foreach ($k in $wf.Keys) { if ($k -cne 'jobs') { $rest[$k] = $wf[$k] } }
            if (Test-ReadsSecret ($rest | ConvertTo-Json -Depth 20)) { $script:OutsideJobs += $f.Name }
            foreach ($id in $wf['jobs'].Keys) {
                $script:JobCount++
                $job = $wf['jobs'][$id]
                if (-not (Test-ReadsSecret ($job | ConvertTo-Json -Depth 20))) { continue }
                if (Test-IsDenylistOnly "$($f.Name)/$id" $job) { continue }
                $script:SecretJobs += @{
                    Key   = "$($f.Name)/$id"
                    Open  = $script:OpenToDispatchers -ccontains "$($f.Name)/$id"
                    Job   = $job
                    First = @($job['steps'])[0]
                }
            }
        }
    }
}

Describe 'jobs that read a repository secret' -Skip:$script:YamlMissing {
    # -ForEach over an empty list generates no tests and passes silently, so
    # prove discovery found the four jobs it should. (Discovery-time values
    # reach a test only through -ForEach.)
    It 'discovered exactly the four mail jobs among <Jobs> jobs' -ForEach @(@{
            Keys = @($script:SecretJobs | ForEach-Object { $_.Key } | Sort-Object)
            Jobs = $script:JobCount
        }) {
        $Jobs | Should -BeGreaterThan 4
        $Keys | Should -Be @(
            'add-from-address.yml/add-from-address'
            'add-received-from-addresses.yml/add-received-from-addresses'
            'remove-unused-from-addresses.yml/remove-unused-from-addresses'
            'send-self-alert.yml/send-self-alert'
        )
    }

    It 'the denylist exemption is <Expected> for: <Name>' -ForEach $script:ExemptionCases {
        $Actual | Should -Be $Expected
    }

    It 'no secret is read outside a job (workflow-level env would reach every job)' -ForEach @(@{
            Files = @($script:OutsideJobs)
        }) {
        $Files | Should -BeNullOrEmpty
    }

    It 'exactly one job is left open to dispatchers, and it exists' -ForEach @(@{
            Open = @($script:SecretJobs | Where-Object { $_.Open } | ForEach-Object { $_.Key })
        }) {
        $Open | Should -Be @('send-self-alert.yml/send-self-alert')
    }

    It '<Key> takes its secrets from the mail environment and nothing reads one before its steps' -ForEach $script:SecretJobs {
        $Job['environment'] | Should -BeExactly 'mail'
        # A container or service definition is resolved before the first step.
        $Job.ContainsKey('container') | Should -BeFalse
        $Job.ContainsKey('services') | Should -BeFalse
        # A reusable-workflow job has no steps to guard.
        $Job.ContainsKey('uses') | Should -BeFalse
    }

    It '<Key> begins with the owner guard' -ForEach ($script:SecretJobs | Where-Object { -not $_.Open }) {
        $First['name'] | Should -BeExactly 'Refuse anyone but the repository owner'
        # The whole condition, exactly. A re-run keeps the original actor,
        # event and inputs, so a manual run needs the owner as BOTH the
        # original actor and this attempt's actor; a scheduled run passes on
        # its first attempt or when the owner re-runs it; act is exempt. A
        # dispatch by the fleet's workflow scheduler counts as a scheduled run.
        $First['if'] | Should -BeExactly "`${{ env.ACT != 'true' && !(((github.event_name == 'schedule' || github.actor == 'asd-fleet-workflow-scheduler[bot]') && (github.run_attempt == 1 || github.triggering_actor == github.repository_owner)) || ((github.event_name != 'schedule' && github.actor != 'asd-fleet-workflow-scheduler[bot]') && github.actor == github.repository_owner && github.triggering_actor == github.repository_owner)) }}"
        $First.ContainsKey('continue-on-error') | Should -BeFalse
        $First.ContainsKey('uses') | Should -BeFalse
        $First.ContainsKey('env') | Should -BeFalse
        @($First['run'] -split "`n" | Where-Object { $_ })[-1].Trim() | Should -BeExactly 'exit 1'
    }

    It '<Key> is open on purpose and carries no guard' -ForEach ($script:SecretJobs | Where-Object { $_.Open }) {
        $First['name'] | Should -Not -BeExactly 'Refuse anyone but the repository owner'
    }
}

Describe 'the guard step refuses when it runs' -Skip:$script:YamlMissing {
    It 'the guard script in <Key> exits 1 and prints one error line' -ForEach ($script:SecretJobs | Where-Object { -not $_.Open }) {
        $out = $First['run'] | bash 2>&1
        $LASTEXITCODE | Should -Be 1
        @($out) | Should -Be @('::error::Only the repository owner may run this workflow.')
    }
}
