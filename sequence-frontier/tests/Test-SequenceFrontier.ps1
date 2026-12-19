$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '..\SequenceFrontier.psm1'
Import-Module -Name $modulePath -Force

function Assert-Equal {
    param(
        [Parameter(Mandatory)][object]$Actual,
        [Parameter(Mandatory)][object]$Expected,
        [Parameter(Mandatory)][string]$Message
    )

    if ($Actual -ne $Expected) {
        throw "$Message (expected '$Expected', got '$Actual')."
    }
}

$response = [PSCustomObject]@{
    categories = @(
        [PSCustomObject]@{
            id = 1
            name = 'Powers'
            entries = @(
                [PSCustomObject]@{
                    name = 'small-C'
                    formula = '2^n-1'
                    parm = 'v=n'
                    oeis = 'A000225'
                    frontier = [PSCustomObject]@{
                        n = 11
                        open_digits = 60
                        open_count = 1
                        kind = 'C'
                    }
                },
                [PSCustomObject]@{
                    name = 'medium-CF'
                    formula = '3^n+1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 17
                        open_digits = 95
                        open_count = 2
                        kind = 'CF'
                    }
                },
                [PSCustomObject]@{
                    name = 'large-U'
                    formula = '5^n-1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 19
                        open_digits = 300
                        open_count = 1
                        kind = 'U'
                    }
                },
                [PSCustomObject]@{
                    name = 'too-large'
                    formula = '7^n+1'
                    parm = 'v=n'
                    oeis = ''
                    frontier = [PSCustomObject]@{
                        n = 23
                        open_digits = 600
                        open_count = 1
                        kind = 'C'
                    }
                },
                [PSCustomObject]@{
                    name = 'frontier-not-computed'
                    formula = '11^n-1'
                    parm = 'v=n'
                    oeis = ''
                }
            )
        }
    )
}

$defaultRows = @(
    Select-FactorTableFrontiers -Response $response -Kinds @('C', 'CF') -MinOpenDigits 80 -MaxOpenDigits 400
)

Assert-Equal -Actual $defaultRows.Count -Expected 1 -Message 'Default status and digit filters'
Assert-Equal -Actual $defaultRows[0].family -Expected 'medium-CF' -Message 'Selected family'
Assert-Equal -Actual $defaultRows[0].open_digits -Expected 95 -Message 'Open digit count'

$withUntested = @(
    Select-FactorTableFrontiers -Response $response -Kinds @('C', 'CF', 'U') -MinOpenDigits 80 -MaxOpenDigits 400
)

Assert-Equal -Actual $withUntested.Count -Expected 2 -Message 'Including U frontiers'

Write-Host 'All SequenceFrontier selection tests passed.' -ForegroundColor Green
