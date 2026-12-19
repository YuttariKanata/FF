Set-StrictMode -Version Latest

function ConvertTo-KyneaBigInteger {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^\d+$')]
        [string]$Decimal
    )

    return [System.Numerics.BigInteger]::Parse(
        $Decimal,
        [Globalization.CultureInfo]::InvariantCulture
    )
}

function Get-KyneaPolynomialData {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(2, 100000)]
        [int]$Index
    )

    if (($Index % 2) -ne 0) {
        throw 'The quartic Kynea representation requires an even index.'
    }

    $two = ConvertTo-KyneaBigInteger -Decimal '2'
    $one = [System.Numerics.BigInteger]::One
    $halfIndex = [int]($Index / 2)
    $root = [System.Numerics.BigInteger]::Pow($two, $halfIndex)
    $root2 = [System.Numerics.BigInteger]::Multiply($root, $root)
    $root4 = [System.Numerics.BigInteger]::Multiply($root2, $root2)

    $polynomialValue = [System.Numerics.BigInteger]::Subtract(
        [System.Numerics.BigInteger]::Add(
            $root4,
            [System.Numerics.BigInteger]::Multiply($two, $root2)
        ),
        $one
    )

    $power = [System.Numerics.BigInteger]::Pow($two, $Index)
    $powerPlusOne = [System.Numerics.BigInteger]::Add($power, $one)
    $directValue = [System.Numerics.BigInteger]::Subtract(
        [System.Numerics.BigInteger]::Multiply($powerPlusOne, $powerPlusOne),
        $two
    )

    if ($polynomialValue -ne $directValue) {
        throw 'Internal Kynea polynomial identity check failed.'
    }

    return [PSCustomObject][ordered]@{
        index             = $Index
        expression        = "(2^$Index+1)^2-2"
        root_exponent     = $halfIndex
        root              = $root.ToString()
        polynomial        = 'x^4+2*x^2-1'
        coefficients      = @(-1, 0, 2, 0, 1)
        degree            = 4
        polynomial_value  = $polynomialValue.ToString()
        digits            = $polynomialValue.ToString().Length
        discriminant      = '-1024'
        signature         = 'r1=2, r2=1'
    }
}

function Get-KyneaFamilyRecord {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Path
    )

    $resolvedPath = (Resolve-Path -LiteralPath $Path).Path
    $document = Get-Content -LiteralPath $resolvedPath -Raw | ConvertFrom-Json -Depth 100

    if (([string]$document.expression -replace '\s', '') -ne '(2^n+1)^2-2') {
        throw "Unexpected family expression in '$resolvedPath'. Expected (2^n+1)^2-2."
    }

    $members = @($document.response.members)
    if ($members.Count -ne 1) {
        throw "Expected exactly one family member, received $($members.Count)."
    }

    $item = $members[0]
    $indexText = [string]$item.x
    if ($indexText -notmatch '^\d+$') {
        throw "Invalid Kynea index: '$indexText'."
    }
    $index = [int]::Parse($indexText, [Globalization.CultureInfo]::InvariantCulture)
    $polynomialData = Get-KyneaPolynomialData -Index $index

    $member = $item.member
    $factorRows = @($item.factors)
    if ($factorRows.Count -eq 0) {
        throw 'The family JSON has no factor list. Re-fetch it with -IncludeFactors.'
    }

    $cofactorRows = @($factorRows | Where-Object { [string]$_.status -eq 'C' })
    if ($cofactorRows.Count -ne 1) {
        throw "Expected exactly one C cofactor, received $($cofactorRows.Count)."
    }

    $cofactorRow = $cofactorRows[0]
    $cofactorExponent = if ($null -eq $cofactorRow.exponent) { 1 } else { [int]$cofactorRow.exponent }
    if ($cofactorExponent -ne 1) {
        throw 'The C cofactor must have exponent 1.'
    }

    $cofactorText = [string]$cofactorRow.base
    $cofactor = ConvertTo-KyneaBigInteger -Decimal $cofactorText
    if ($cofactorText.Length -ne [int]$cofactorRow.digits) {
        throw 'The cofactor digit count does not match its decimal representation.'
    }

    $factorProduct = [System.Numerics.BigInteger]::One
    $knownFactors = [System.Collections.Generic.List[object]]::new()
    $knownPrimeResiduesValid = $true

    foreach ($factorRow in $factorRows) {
        $baseText = [string]$factorRow.base
        $baseValue = ConvertTo-KyneaBigInteger -Decimal $baseText
        $exponent = if ($null -eq $factorRow.exponent) { 1 } else { [int]$factorRow.exponent }
        if ($exponent -lt 1) {
            throw "Invalid factor exponent for $baseText."
        }

        for ($i = 0; $i -lt $exponent; $i++) {
            $factorProduct = [System.Numerics.BigInteger]::Multiply($factorProduct, $baseValue)
        }

        if ([string]$factorRow.status -eq 'P') {
            $residue = [int][System.Numerics.BigInteger]::Remainder(
                $baseValue,
                (ConvertTo-KyneaBigInteger -Decimal '8')
            )
            if (($baseValue.IsEven) -or ($residue -notin @(1, 7))) {
                $knownPrimeResiduesValid = $false
            }

            $knownFactors.Add([PSCustomObject][ordered]@{
                base     = $baseText
                exponent = $exponent
                digits   = $baseText.Length
                status   = [string]$factorRow.status
            })
        }
    }

    $fullValue = ConvertTo-KyneaBigInteger -Decimal $polynomialData.polynomial_value
    if ($factorProduct -ne $fullValue) {
        throw 'Exact factor-product verification failed: the supplied factors do not multiply to the Kynea term.'
    }

    if ([int]$member.digits -ne $polynomialData.digits) {
        throw 'The member digit count does not match the recomputed Kynea term.'
    }

    $cofactorResidue = [int][System.Numerics.BigInteger]::Remainder(
        $cofactor,
        (ConvertTo-KyneaBigInteger -Decimal '8')
    )
    if (($cofactorResidue -notin @(1, 7)) -or (-not $knownPrimeResiduesValid)) {
        throw 'The observed factors violate the necessary p = ±1 (mod 8) condition.'
    }

    $root = ConvertTo-KyneaBigInteger -Decimal $polynomialData.root
    $root2 = [System.Numerics.BigInteger]::Multiply($root, $root)
    $root4 = [System.Numerics.BigInteger]::Multiply($root2, $root2)
    $rootPolynomialValue = [System.Numerics.BigInteger]::Subtract(
        [System.Numerics.BigInteger]::Add(
            $root4,
            [System.Numerics.BigInteger]::Multiply(
                (ConvertTo-KyneaBigInteger -Decimal '2'),
                $root2
            )
        ),
        [System.Numerics.BigInteger]::One
    )

    if ([System.Numerics.BigInteger]::Remainder($rootPolynomialValue, $cofactor) -ne [System.Numerics.BigInteger]::Zero) {
        throw 'The quartic root relation does not hold modulo the C cofactor.'
    }

    $cofactorFid = [string]$cofactorRow.fid
    if ([string]::IsNullOrWhiteSpace($cofactorFid)) {
        throw 'The C cofactor has no FactorDB fid; refresh the family record before running.'
    }

    return [PSCustomObject][ordered]@{
        source_file              = $resolvedPath
        expression               = $polynomialData.expression
        index                    = $index
        member_fid               = [string]$member.id.fid
        member_status            = [string]$member.status
        member_digits            = $polynomialData.digits
        member_decimal           = $polynomialData.polynomial_value
        cofactor_fid             = $cofactorFid
        cofactor_status          = [string]$cofactorRow.status
        cofactor_digits          = $cofactorText.Length
        cofactor_decimal         = $cofactorText
        known_factors            = @($knownFactors.ToArray())
        known_factor_count       = $knownFactors.Count
        known_prime_residues_ok  = $knownPrimeResiduesValid
        cofactor_residue_mod_8   = $cofactorResidue
        product_verified         = $true
        quartic_root_verified    = $true
        polynomial               = $polynomialData.polynomial
        polynomial_coefficients  = @($polynomialData.coefficients)
        polynomial_degree        = $polynomialData.degree
        root_exponent            = $polynomialData.root_exponent
        root                     = $polynomialData.root
        discriminant             = $polynomialData.discriminant
        signature                = $polynomialData.signature
    }
}

Export-ModuleMember -Function ConvertTo-KyneaBigInteger, Get-KyneaPolynomialData, Get-KyneaFamilyRecord
