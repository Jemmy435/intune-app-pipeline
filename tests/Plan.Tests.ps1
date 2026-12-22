# The decision after each look at the pilot: go on, wait, stop or ask.

BeforeAll {
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '../src/AppPipeline/AppPipeline.psd1') -Force
    Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath 'FakeIntune.psm1') -Force
    $config = New-TestConfig
}

Describe 'Get-RingDecision' {
    It '<Ring>, started <Since>, now <Now> (UTC), <Installed> good and <Failed> bad: <Expected>' -TestCases @(
        # 21 December 2026 is a Monday. Singapore is eight hours ahead of UTC.
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-21 05:00'; Installed = 9; Failed = 0; Expected = 'Wait' }
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-23 23:00'; Installed = 2; Failed = 0; Expected = 'Promote' } # Thursday 07:00 there
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-23 15:00'; Installed = 2; Failed = 0; Expected = 'Wait' } # still Wednesday there
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-24 16:30'; Installed = 2; Failed = 0; Expected = 'Wait' } # Friday 00:30 there
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-24 00:00'; Installed = 1; Failed = 0; Expected = 'Wait' }
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-28 00:00'; Installed = 1; Failed = 0; Expected = 'Ask' }
        @{ Ring = 'pilot'; Since = '2026-12-21 00:00'; Now = '2026-12-21 05:00'; Installed = 9; Failed = 1; Expected = 'Stop' }
        @{ Ring = 'everyone'; Since = '2026-12-21 00:00'; Now = '2026-12-22 00:00'; Installed = 0; Failed = 2; Expected = 'Done' }
        @{ Ring = 'everyone'; Since = '2026-12-21 00:00'; Now = '2026-12-22 00:00'; Installed = 0; Failed = 3; Expected = 'Stop' }
        @{ Ring = 'everyone'; Since = '2026-12-21 00:00'; Now = '2026-12-22 00:00'; Installed = 28; Failed = 3; Expected = 'Done' }
        @{ Ring = 'everyone'; Since = '2026-12-21 00:00'; Now = '2026-12-22 00:00'; Installed = 27; Failed = 3; Expected = 'Stop' }
    ) {
        param($Ring, $Since, $Now, $Installed, $Failed, $Expected)
        $utc = { param($Text) [datetime]::SpecifyKind([datetime]::ParseExact($Text, 'yyyy-MM-dd HH:mm', [cultureinfo]::InvariantCulture), 'Utc') }
        $decision = Get-RingDecision -Config $config -Now (& $utc $Now) `
            -Entry ([pscustomobject]@{ Ring = $Ring; Since = (& $utc $Since); Asked = $null }) `
            -Result ([pscustomobject]@{ Installed = $Installed; Failed = $Failed; ErrorCode = @() })
        $decision.Action | Should -Be $Expected
        $decision.Reason | Should -Not -BeNullOrEmpty
    }
}
