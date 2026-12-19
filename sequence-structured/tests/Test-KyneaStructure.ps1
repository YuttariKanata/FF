$ErrorActionPreference = 'Stop'

$modulePath = Join-Path $PSScriptRoot '..\KyneaStructure.psm1'
Import-Module $modulePath -Force

function Assert-Equal {
    param(
        [Parameter(Mandatory)][object]$Actual,
        [Parameter(Mandatory)][object]$Expected,
        [Parameter(Mandatory)][string]$Message
    )
    if ($Actual -ne $Expected) {
        throw "$Message Expected '$Expected'; received '$Actual'."
    }
}

$cofactor = '882457611771156401621752370271867793943987952674667462700487721311764385406168787855621204495402500528752334525047'
$known = @(
    @{ base = '7'; exponent = 2; status = 'P'; digits = 1 }
    @{ base = '23'; exponent = 1; status = 'P'; digits = 2 }
    @{ base = '41'; exponent = 1; status = 'P'; digits = 2 }
    @{ base = '1399'; exponent = 1; status = 'P'; digits = 4 }
    @{ base = '14009367989982149894024497'; exponent = 1; status = 'P'; digits = 26 }
)
$factorRows = @($known) + @(
    @{ base = $cofactor; exponent = 1; status = 'C'; digits = $cofactor.Length; fid = 123456789 }
)

$fixture = [PSCustomObject][ordered]@{
    expression = '(2^n+1)^2-2'
    response = [PSCustomObject]@{
        members = @(
            [PSCustomObject]@{
                x = '244'
                term = '(2^244+1)^2-2'
                member = [PSCustomObject]@{
                    digits = 147
                    status = 'CF'
                    id = [PSCustomObject]@{ fid = 123456 }
                }
                factors = $factorRows
            }
        )
    }
}

$tempPath = Join-Path ([IO.Path]::GetTempPath()) ("kynea-test-" + [Guid]::NewGuid().ToString('N') + '.json')
try {
    $fixture | ConvertTo-Json -Depth 30 | Set-Content -LiteralPath $tempPath -Encoding utf8

    $polynomial = Get-KyneaPolynomialData -Index 244
    Assert-Equal $polynomial.root_exponent 122 'The root exponent must be n/2.'
    Assert-Equal $polynomial.polynomial 'x^4+2*x^2-1' 'Unexpected quartic polynomial.'
    Assert-Equal $polynomial.digits 147 'K244 must have 147 digits.'

    $record = Get-KyneaFamilyRecord -Path $tempPath
    Assert-Equal $record.index 244 'Wrong index was read.'
    Assert-Equal $record.member_digits 147 'Wrong parent digit count.'
    Assert-Equal $record.cofactor_digits 114 'Wrong cofactor digit count.'
    Assert-Equal $record.known_factor_count 5 'Wrong count of known prime factors.'
    Assert-Equal $record.product_verified $true 'The exact product must be verified.'
    Assert-Equal $record.quartic_root_verified $true 'The quartic root relation must be verified.'
    Assert-Equal $record.cofactor_residue_mod_8 7 'Unexpected cofactor residue modulo 8.'

    $oddIndexRejected = $false
    try {
        Get-KyneaPolynomialData -Index 243 | Out-Null
    }
    catch {
        $oddIndexRejected = $true
    }
    Assert-Equal $oddIndexRejected $true 'Odd Kynea indices must not use the quartic representation.'

    Write-Host 'All Kynea structure tests passed.' -ForegroundColor Green
}
finally {
    if (Test-Path -LiteralPath $tempPath) {
        Remove-Item -LiteralPath $tempPath -Force
    }
}
