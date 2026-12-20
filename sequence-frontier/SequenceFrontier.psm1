Set-StrictMode -Version Latest

$script:FactorDbEndpoint = 'https://factordb.com/rpc'
$script:LastFactorDbCall = $null

function Get-FactorDbProperty {
    [CmdletBinding()]
    param(
        [AllowNull()]
        [object]$InputObject,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Name
    )

    if ($null -eq $InputObject) {
        return $null
    }

    if ($InputObject -is [System.Collections.IDictionary]) {
        foreach ($key in $InputObject.Keys) {
            if ([string]$key -ieq $Name) {
                return $InputObject[$key]
            }
        }
        return $null
    }

    $property = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $property) {
        return $null
    }
    return $property.Value
}


function Get-FactorDbApiToken {
    $token = [Environment]::GetEnvironmentVariable('FF_FACTORDB_API_TOKEN', [EnvironmentVariableTarget]::Process)
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        return $token
    }

    $tokenPath = [Environment]::GetEnvironmentVariable('FF_FACTORDB_TOKEN_FILE', [EnvironmentVariableTarget]::Process)
    if ([string]::IsNullOrWhiteSpace($tokenPath)) {
        $localAppData = $env:LOCALAPPDATA
        if ([string]::IsNullOrWhiteSpace($localAppData)) {
            return $null
        }
        $tokenPath = Join-Path (Join-Path $localAppData 'FF') 'factordb-token.dpapi'
    }

    if (-not (Test-Path -LiteralPath $tokenPath -PathType Leaf)) {
        return $null
    }

    $encrypted = (Get-Content -LiteralPath $tokenPath -Raw).Trim()
    if ([string]::IsNullOrWhiteSpace($encrypted)) {
        throw "FactorDB token file is empty: $tokenPath. Re-run Set-FactorDbToken.ps1."
    }

    $secureToken = ConvertTo-SecureString -String $encrypted
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secureToken)
    try {
        return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    }
    finally {
        [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        $secureToken.Dispose()
    }
}

function Invoke-FactorDbRpc {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Method,

        [hashtable]$Params = @{},

        [ValidateRange(1, 5)]
        [int]$MaxAttempts = 3
    )

    $headers = @{}
    $token = Get-FactorDbApiToken
    if (-not [string]::IsNullOrWhiteSpace($token)) {
        $headers['X-Fdb-User-Token'] = $token
    }

    $request = [ordered]@{
        jsonrpc = '2.0'
        id      = 1
        method  = $Method
        params  = $Params
    }
    $body = $request | ConvertTo-Json -Depth 50 -Compress

    $response = $null
    for ($attempt = 1; $attempt -le $MaxAttempts; $attempt++) {
        if ($null -ne $script:LastFactorDbCall) {
            $elapsed = ((Get-Date) - $script:LastFactorDbCall).TotalMilliseconds
            $waitMs = [math]::Ceiling(650 - $elapsed)
            if ($waitMs -gt 0) {
                Start-Sleep -Milliseconds ([int]$waitMs)
            }
        }

        $script:LastFactorDbCall = Get-Date

        try {
            $response = Invoke-RestMethod -Uri $script:FactorDbEndpoint -Method Post -UserAgent 'FF-SequenceFrontier/0.1 (+https://github.com/YuttariKanata/FF)' -ContentType 'application/json' -Body $body -TimeoutSec 60 -Headers $headers -HttpVersion ([Version]'1.1') -DisableKeepAlive
            break
        }
        catch {
            $statusCode = $null
            try {
                $statusCode = [int]$_.Exception.Response.StatusCode
            }
            catch {}

            if ($statusCode -eq 429) {
                throw 'FactorDB returned HTTP 429. Requests were stopped; wait before trying again.'
            }

            $exceptionText = $_.Exception.ToString()
            $transient = ($statusCode -ge 500 -and $statusCode -le 599) -or
                ($exceptionText -match '(?i)response ended prematurely|ResponseEnded|underlying connection was closed|connection.*(reset|aborted)|temporarily unavailable|timed out')

            if (-not $transient -or $attempt -ge $MaxAttempts) {
                throw
            }

            $delaySeconds = [int](2 * [math]::Pow(2, $attempt - 1))
            Write-Warning "Temporary FactorDB transport failure during '$Method' (attempt $attempt/$MaxAttempts). Retrying in $delaySeconds seconds."
            Start-Sleep -Seconds $delaySeconds
        }
    }

    if ($null -eq $response) {
        throw "FactorDB returned no response for '$Method'."
    }

    $rpcError = Get-FactorDbProperty -InputObject $response -Name 'error'
    if ($null -ne $rpcError) {
        throw "FactorDB RPC error ($($rpcError.code)): $($rpcError.message)"
    }

    $result = Get-FactorDbProperty -InputObject $response -Name 'result'
    if ($null -eq $result) {
        throw "FactorDB returned no result for '$Method'."
    }

    return $result
}

function Get-FactorTables {
    [CmdletBinding()]
    param()

    return Invoke-FactorDbRpc -Method 'factor_tables' -Params @{}
}

function Get-FactorDbSequences {
    [CmdletBinding()]
    param(
        [ValidateRange(1, 100000)]
        [int]$Type = 1,

        [ValidateRange(-1, 100000)]
        [int]$Category = 0,

        [ValidateRange(0, 2147483647)]
        [int]$Offset = 0,

        [ValidateRange(1, 500)]
        [int]$Limit = 100,

        [ValidateSet('open', 'merge', 'cycle', 'terminus', 'merge-open', 'merge-terminus', 'merge-cycle')]
        [string]$EndKind = 'open',

        [ValidateSet('length', 'start', 'driver', 'composite')]
        [string]$Sort = 'length',

        [ValidateSet('asc', 'desc')]
        [string]$Direction = 'asc',

        [switch]$All,

        [string]$After = '',

        [ValidateRange(-1, 65)]
        [int]$MaxCategory = -1
    )

    if (-not $All -and (-not [string]::IsNullOrWhiteSpace($After) -or $MaxCategory -ge 0)) {
        throw 'After and MaxCategory are only valid with -All.'
    }

    $params = @{
        type = $Type
        limit = $Limit
        end_kind = $EndKind
        sort = $Sort
        dir = $Direction
    }

    if ($All) {
        $params['all'] = $true
        if (-not [string]::IsNullOrWhiteSpace($After)) {
            $params['after'] = $After
        }
        if ($MaxCategory -ge 0) {
            $params['max_category'] = $MaxCategory
        }
    }
    else {
        $params['offset'] = $Offset
        if ($Category -ge 0) {
            $params['category'] = $Category
        }
    }

    return Invoke-FactorDbRpc -Method 'list_sequences' -Params $params
}


function ConvertTo-FactorDbWireTarget {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start
    )

    $value = $Start.Trim()
    if ($value -match '\Aid:([0-9]+)\z') {
        return @{ id = [long]::Parse($Matches[1], [Globalization.CultureInfo]::InvariantCulture) }
    }
    return @{ expr = $value }
}

function ConvertFrom-FactorDbSequenceViewFrontier {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$View,

        [Parameter(Mandatory)]
        [ValidateRange(1, 100000)]
        [int]$Type,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start
    )

    $get = Get-FactorDbProperty -InputObject $View -Name 'get'
    $terms = @(Get-FactorDbProperty -InputObject $get -Name 'terms')
    if ($terms.Count -eq 0) {
        return @()
    }

    $term = $terms[-1]
    $termIndex = Get-FactorDbProperty -InputObject $term -Name 'index'
    $factors = @(Get-FactorDbProperty -InputObject $term -Name 'factors')
    $rows = [System.Collections.Generic.List[object]]::new()

    foreach ($factor in $factors) {
        $status = [string](Get-FactorDbProperty -InputObject $factor -Name 'status')
        if ($status -ne 'C') {
            continue
        }

        $number = [string](Get-FactorDbProperty -InputObject $factor -Name 'base')
        if ($number -notmatch '\A[0-9]+\z') {
            continue
        }

        $digitsValue = Get-FactorDbProperty -InputObject $factor -Name 'digits'
        $digits = if ($null -eq $digitsValue) { $number.Length } else { [int]$digitsValue }
        if ($digits -ne $number.Length) {
            throw "Sequence frontier factor digit count mismatch for type $Type, start $Start."
        }

        $exponentValue = Get-FactorDbProperty -InputObject $factor -Name 'exponent'
        $factorId = Get-FactorDbProperty -InputObject $factor -Name 'fid'
        $rows.Add([PSCustomObject][ordered]@{
            table = 'C'
            digits = $digits
            number = $number
            sequence_type = $Type
            sequence_types = [string]$Type
            sequence_type_count = 1
            sequence_type_limited = $false
            sequence_category = ''
            sequence_position = if ($null -eq $termIndex) { '' } else { [string]$termIndex }
            sequence_start = $Start
            sequence_start_id = $Start
            sequence_length = Get-FactorDbProperty -InputObject $get -Name 'length'
            sequence_end = 'open'
            factor_exponent = if ($null -eq $exponentValue) { 1 } else { [int]$exponentValue }
            factor_id = if ($null -eq $factorId) { '' } else { [string]$factorId }
        })
    }

    return @($rows.ToArray())
}

function Get-FactorDbSequenceStatus {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [ValidateRange(1, 100000)]
        [int]$Type = 1
    )

    return Invoke-FactorDbRpc -Method 'sequence_status' -Params @{
        start = (ConvertTo-FactorDbWireTarget -Start $Start)
        type = $Type
    }
}

function Get-FactorDbSequenceView {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [ValidateRange(1, 100000)]
        [int]$Type = 1,

        [ValidateSet('all', 'last', 'range')]
        [string]$Part = 'last',

        [ValidateRange(0, 2147483647)]
        [int]$From = 0,

        [ValidateRange(0, 2147483647)]
        [int]$To = 0,

        [switch]$Extend
    )

    $params = @{
        start = (ConvertTo-FactorDbWireTarget -Start $Start)
        type = $Type
        part = $Part
        extend = [bool]$Extend
    }
    if ($Part -eq 'range') {
        $params['fr'] = $From
        if ($To -gt 0) {
            $params['to'] = $To
        }
    }

    return Invoke-FactorDbRpc -Method 'sequence_view' -Params $params
}

function Get-FactorDbSequenceTerms {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [ValidateRange(0, 2147483647)]
        [int]$From = 0,

        [ValidateRange(1, 100000)]
        [int]$Type = 1
    )

    return Invoke-FactorDbRpc -Method 'get_sequence' -Params @{
        start = (ConvertTo-FactorDbWireTarget -Start $Start)
        from = $From
        type = $Type
    }
}

function Invoke-FactorDbSequenceExtension {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [ValidateRange(1, 1000)]
        [int]$Steps = 1,

        [ValidateRange(1, 100000)]
        [int]$Type = 1
    )

    if ($PSCmdlet.ShouldProcess("type $Type sequence starting at $Start", "Extend by $Steps term(s)")) {
        return Invoke-FactorDbRpc -Method 'extend_sequence' -Params @{
            start = (ConvertTo-FactorDbWireTarget -Start $Start)
            steps = $Steps
            type = $Type
        }
    }
}

function Set-FactorDbSequenceTracking {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Start,

        [Parameter(Mandatory)]
        [bool]$Track,

        [ValidateRange(1, 100000)]
        [int]$Type = 1
    )

    if ($PSCmdlet.ShouldProcess("type $Type sequence starting at $Start", "Set tracking to $Track")) {
        return Invoke-FactorDbRpc -Method 'sequence_track' -Params @{
            start = (ConvertTo-FactorDbWireTarget -Start $Start)
            type = $Type
            track = $Track
        }
    }
}

function Get-FactorDbSequenceEnds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateRange(1, 100000)]
        [int]$Type,

        [ValidateRange(1, 10000)]
        [int]$MinDigits = 1,

        [ValidateRange(0, 10000)]
        [int]$MaxDigits = 0,

        [ValidateRange(1, 50000)]
        [int]$Count = 1000
    )

    if ($MaxDigits -gt 0 -and $MaxDigits -lt $MinDigits) {
        throw 'MaxDigits must be zero (unbounded) or greater than or equal to MinDigits.'
    }

    $params = @{
        type = $Type
        start_min = '1'
        start_max = '10^65'
        min_digits = $MinDigits
        max_digits = $MaxDigits
        count = $Count
        random = $false
    }

    return Invoke-FactorDbRpc -Method 'download_seq_ends' -Params $params
}

function ConvertFrom-FactorDbSequenceEnds {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [ValidateRange(1, 100000)]
        [int]$Type,

        [ValidateRange(1, 10000)]
        [int]$MinDigits = 1,

        [ValidateRange(0, 10000)]
        [int]$MaxDigits = 0,

        [ValidateRange(1, 50000)]
        [int]$Count = 1000
    )

    if ($MaxDigits -gt 0 -and $MaxDigits -lt $MinDigits) {
        throw 'MaxDigits must be zero (unbounded) or greater than or equal to MinDigits.'
    }

    $numbers = @(Get-FactorDbProperty -InputObject $Response -Name 'numbers')
    $reportedCount = Get-FactorDbProperty -InputObject $Response -Name 'count'
    if ($null -eq $reportedCount) {
        $reportedCount = $numbers.Count
    }
    $isLimited = [bool](Get-FactorDbProperty -InputObject $Response -Name 'limited') -or
        ($Count -gt 0 -and $numbers.Count -ge $Count)

    $rows = [System.Collections.Generic.List[object]]::new()
    foreach ($numberValue in $numbers) {
        $number = [string]$numberValue
        # The API may return compact expressions for simple forms. This workflow
        # intentionally keeps decimal C values only; expression candidates are
        # better handled by the dedicated special-form/SNFS workflow.
        if ($number -notmatch '\A[0-9]+\z') {
            continue
        }

        $digits = $number.Length
        if ($digits -lt $MinDigits -or ($MaxDigits -gt 0 -and $digits -gt $MaxDigits)) {
            continue
        }

        $rows.Add([PSCustomObject][ordered]@{
            table = 'C'
            digits = $digits
            number = $number
            sequence_type = $Type
            sequence_types = [string]$Type
            sequence_type_count = [int]$reportedCount
            sequence_type_limited = $isLimited
            sequence_category = ''
            sequence_position = ''
            sequence_start = ''
            sequence_start_id = ''
            sequence_length = ''
            sequence_end = 'open'
            factor_exponent = 1
            factor_id = ''
        })
    }

    return @($rows.ToArray())
}

function ConvertFrom-FactorDbWalkListing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [Parameter(Mandatory)]
        [ValidateRange(1, 100000)]
        [int]$Type,

        [ValidateRange(1, 10000)]
        [int]$MinDigits = 1,

        [ValidateRange(1, 10000)]
        [int]$MaxDigits = 10000
    )

    if ($MaxDigits -lt $MinDigits) {
        throw 'MaxDigits must be greater than or equal to MinDigits.'
    }

    $sequences = @(Get-FactorDbProperty -InputObject $Response -Name 'sequences')
    $rows = [System.Collections.Generic.List[object]]::new()

    foreach ($sequence in $sequences) {
        $end = Get-FactorDbProperty -InputObject $sequence -Name 'end'
        $endKind = [string](Get-FactorDbProperty -InputObject $end -Name 'kind')
        if ($endKind -ne 'open') {
            continue
        }

        $factors = @(Get-FactorDbProperty -InputObject $sequence -Name 'factors')
        $blockers = [System.Collections.Generic.List[object]]::new()
        foreach ($factor in $factors) {
            $factorStatus = [string](Get-FactorDbProperty -InputObject $factor -Name 'status')
            if ($factorStatus -ne 'C') {
                continue
            }

            $number = [string](Get-FactorDbProperty -InputObject $factor -Name 'base')
            $digitsValue = Get-FactorDbProperty -InputObject $factor -Name 'digits'
            if ($null -eq $digitsValue) {
                if ($number -notmatch '\A[0-9]+\z') {
                    continue
                }
                $digits = $number.Length
            }
            else {
                $digits = [int]$digitsValue
            }

            # FactorDB abbreviates very large factor bases (base + tail + digits).
            # Apply the requested digit window before requiring a full decimal base.
            if ($digits -lt $MinDigits -or $digits -gt $MaxDigits) {
                continue
            }
            if ($number -notmatch '\A[0-9]+\z') {
                continue
            }
            if ($digits -ne $number.Length) {
                throw "Sequence listing returned an abbreviated base inside the requested digit range for type $Type (digits=$digits, base_length=$($number.Length))."
            }

            $exponentValue = Get-FactorDbProperty -InputObject $factor -Name 'exponent'
            $factorId = Get-FactorDbProperty -InputObject $factor -Name 'fid'
            $blockers.Add([PSCustomObject][ordered]@{
                number = $number
                digits = $digits
                exponent = if ($null -eq $exponentValue) { 1 } else { [int]$exponentValue }
                factor_id = if ($null -eq $factorId) { '' } else { [string]$factorId }
                status = $factorStatus
            })
        }

        if ($blockers.Count -eq 0) {
            continue
        }

        $start = [string](Get-FactorDbProperty -InputObject $sequence -Name 'start')
        $startId = [string](Get-FactorDbProperty -InputObject $sequence -Name 'start_id')
        $startExpValue = Get-FactorDbProperty -InputObject $sequence -Name 'start_exp'
        $startExp = if ($null -eq $startExpValue) { 1 } else { [int]$startExpValue }

        $displayStart = if (-not [string]::IsNullOrWhiteSpace($start)) { $start } else { $startId }
        if (-not [string]::IsNullOrWhiteSpace($start)) {
            $startArg = $start
        }
        elseif (-not [string]::IsNullOrWhiteSpace($startId)) {
            if ($startExp -gt 1) {
                $startArg = '#{0}^{1}' -f $startId, $startExp
            }
            else {
                $startArg = 'id:' + $startId
            }
        }
        else {
            continue
        }

        $minBlockerDigits = ($blockers | Measure-Object -Property digits -Minimum).Minimum
        $maxBlockerDigits = ($blockers | Measure-Object -Property digits -Maximum).Maximum
        $length = Get-FactorDbProperty -InputObject $sequence -Name 'length'
        $lastId = Get-FactorDbProperty -InputObject $sequence -Name 'last_id'
        $tracked = Get-FactorDbProperty -InputObject $sequence -Name 'tracked'

        $rows.Add([PSCustomObject][ordered]@{
            table = 'C'
            sequence_type = $Type
            sequence_start = $displayStart
            sequence_start_arg = $startArg
            sequence_start_id = $startId
            sequence_start_exponent = $startExp
            sequence_length = $length
            sequence_last_id = if ($null -eq $lastId) { '' } else { [string]$lastId }
            sequence_end = $endKind
            sequence_tracked = if ($null -eq $tracked) { $false } else { [bool]$tracked }
            c_factor_count = $blockers.Count
            min_c_digits = [int]$minBlockerDigits
            max_c_digits = [int]$maxBlockerDigits
            blockers = @($blockers.ToArray())
        })
    }

    return @($rows.ToArray())
}

function ConvertFrom-FactorDbSequenceListing {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [ValidateRange(1, 100000)]
        [int]$Type = 1,

        [ValidateRange(-1, 100000)]
        [int]$Category = 0,

        [ValidateRange(0, 2147483647)]
        [int]$Offset = 0,

        [ValidateRange(1, 10000)]
        [int]$MinDigits = 1,

        [ValidateRange(0, 10000)]
        [int]$MaxDigits = 0,

        [ValidateSet('C', 'U')]
        [string[]]$Statuses = @('C', 'U')
    )

    if ($MaxDigits -gt 0 -and $MaxDigits -lt $MinDigits) {
        throw 'MaxDigits must be zero (unbounded) or greater than or equal to MinDigits.'
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $sequences = @(Get-FactorDbProperty -InputObject $Response -Name 'sequences')
    $sequenceIndex = $Offset

    foreach ($sequence in $sequences) {
        $sequenceIndex++
        $factors = @(Get-FactorDbProperty -InputObject $sequence -Name 'factors')
        foreach ($factor in $factors) {
            $status = [string](Get-FactorDbProperty -InputObject $factor -Name 'status')
            if ($Statuses -notcontains $status) {
                continue
            }

            $number = [string](Get-FactorDbProperty -InputObject $factor -Name 'base')
            if ($number -notmatch '\A[0-9]+\z') {
                continue
            }

            $digits = $number.Length
            if ($digits -lt $MinDigits -or ($MaxDigits -gt 0 -and $digits -gt $MaxDigits)) {
                continue
            }

            $exponentValue = Get-FactorDbProperty -InputObject $factor -Name 'exponent'
            $factorId = Get-FactorDbProperty -InputObject $factor -Name 'fid'
            $rows.Add([PSCustomObject][ordered]@{
                table = $status
                digits = $digits
                number = $number
                sequence_type = $Type
                sequence_category = $Category
                sequence_position = $sequenceIndex
                sequence_start = [string](Get-FactorDbProperty -InputObject $sequence -Name 'start')
                sequence_start_id = [string](Get-FactorDbProperty -InputObject $sequence -Name 'start_id')
                sequence_length = Get-FactorDbProperty -InputObject $sequence -Name 'length'
                sequence_end = [string](Get-FactorDbProperty -InputObject $sequence -Name 'end')
                factor_exponent = if ($null -eq $exponentValue) { 1 } else { [int]$exponentValue }
                factor_id = if ($null -eq $factorId) { '' } else { [string]$factorId }
            })
        }
    }

    return @($rows.ToArray())
}

function Get-FactorFamily {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string]$Expression,

        [Parameter(Mandatory)]
        [ValidatePattern('^-?\d+$')]
        [string]$Start,

        [ValidateRange(1, 100)]
        [int]$Count = 20,

        [switch]$IncludeFactors
    )

    $startValue = $Start
    [long]$parsedStart = 0
    if ([long]::TryParse($Start, [Globalization.NumberStyles]::Integer, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsedStart)) {
        $startValue = $parsedStart
    }

    $params = @{
        expr  = $Expression
        start = $startValue
        limit = $Count
    }
    if ($IncludeFactors) {
        $params['factors'] = $true
    }

    return Invoke-FactorDbRpc -Method 'get_family' -Params $params
}

function Select-FactorTableFrontiers {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [ValidateSet('C', 'CF', 'U', 'new')]
        [string[]]$Kinds = @('C', 'CF'),

        [ValidateRange(1, 10000)]
        [int]$MinOpenDigits = 1,

        [ValidateRange(0, 10000)]
        [int]$MaxOpenDigits = 0
    )

    if ($Kinds.Count -eq 0) {
        throw 'At least one frontier kind must be selected.'
    }
    if ($MaxOpenDigits -gt 0 -and $MaxOpenDigits -lt $MinOpenDigits) {
        throw 'MaxOpenDigits must be zero (unbounded) or greater than or equal to MinOpenDigits.'
    }

    $rows = [System.Collections.Generic.List[object]]::new()
    $categories = @(Get-FactorDbProperty -InputObject $Response -Name 'categories')

    foreach ($category in $categories) {
        $entries = @(Get-FactorDbProperty -InputObject $category -Name 'entries')
        foreach ($entry in $entries) {
            $frontier = Get-FactorDbProperty -InputObject $entry -Name 'frontier'
            if ($null -eq $frontier) {
                continue
            }

            $kind = [string](Get-FactorDbProperty -InputObject $frontier -Name 'kind')
            if ($Kinds -notcontains $kind) {
                continue
            }

            $openDigitsValue = Get-FactorDbProperty -InputObject $frontier -Name 'open_digits'
            $openDigits = if ($null -eq $openDigitsValue) { 0 } else { [int]$openDigitsValue }
            if ($openDigits -lt $MinOpenDigits) {
                continue
            }
            if ($MaxOpenDigits -gt 0 -and $openDigits -gt $MaxOpenDigits) {
                continue
            }

            $openCountValue = Get-FactorDbProperty -InputObject $frontier -Name 'open_count'
            $openCount = if ($null -eq $openCountValue) { 0 } else { [int]$openCountValue }

            $rows.Add([PSCustomObject][ordered]@{
                category_id = [string](Get-FactorDbProperty -InputObject $category -Name 'id')
                category    = [string](Get-FactorDbProperty -InputObject $category -Name 'name')
                family      = [string](Get-FactorDbProperty -InputObject $entry -Name 'name')
                formula     = [string](Get-FactorDbProperty -InputObject $entry -Name 'formula')
                parm        = [string](Get-FactorDbProperty -InputObject $entry -Name 'parm')
                oeis        = [string](Get-FactorDbProperty -InputObject $entry -Name 'oeis')
                frontier_n  = [string](Get-FactorDbProperty -InputObject $frontier -Name 'n')
                open_digits = $openDigits
                open_count  = $openCount
                kind        = $kind
            })
        }
    }

    return @($rows.ToArray() | Sort-Object -Property @{ Expression = 'open_digits'; Ascending = $true }, @{ Expression = 'open_count'; Ascending = $true }, @{ Expression = 'category'; Ascending = $true }, @{ Expression = 'family'; Ascending = $true })
}

function Get-FactorDownload {
    [CmdletBinding()]
    param(
        [ValidateSet('C', 'CF', 'PRP', 'U', 'P')]
        [string]$Table = 'C',

        [ValidateRange(1, 10000)]
        [int]$Digits = 100,

        [ValidateRange(1, 50000)]
        [int]$Count = 100,

        [switch]$Random,
        [switch]$RandomLast,
        [switch]$Regular,
        [switch]$Terms,
        [switch]$Decimal,

        [ValidateRange(1, 5)]
        [int]$MaxAttempts = 5
    )

    if ($Random -and $RandomLast) {
        throw 'Random and RandomLast cannot be used together.'
    }
    if ($Terms -and $Decimal) {
        throw 'Terms and Decimal cannot be used together.'
    }

    $params = @{
        table  = $Table
        digits = $Digits
        count  = $Count
    }

    if ($Random) { $params['random'] = $true }
    if ($RandomLast) { $params['random_last'] = $true }
    if ($Regular) { $params['regular'] = $true }
    if ($Terms) { $params['terms'] = $true }
    if ($Decimal) { $params['decimal'] = $true }

    return Invoke-FactorDbRpc -Method 'download' -Params $params -MaxAttempts $MaxAttempts
}

function Get-FactorNumberDetails {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Number,

        [ValidateRange(0, 2)]
        [int]$Detail = 2,

        [switch]$IncludeDecimal,
        [switch]$IncludeSnfs
    )

    if ($IncludeSnfs -and $Detail -lt 2) {
        throw 'SNFS details require Detail=2.'
    }

    $params = @{
        target = @{ expr = $Number }
        detail = $Detail
    }
    if ($IncludeDecimal) {
        $params['decimal'] = $true
    }
    if ($IncludeSnfs) {
        $params['snfs'] = $true
    }

    return Invoke-FactorDbRpc -Method 'get_number' -Params $params
}

function ConvertFrom-FactorDownload {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [object]$Response,

        [Parameter(Mandatory)]
        [ValidateSet('C', 'CF', 'PRP', 'U', 'P')]
        [string]$Table,

        [Parameter(Mandatory)]
        [ValidateRange(1, 10000)]
        [int]$RequestedDigits,

        [switch]$ExactDigits
    )

    $numbers = @(Get-FactorDbProperty -InputObject $Response -Name 'numbers')
    $rows = [System.Collections.Generic.List[object]]::new()

    foreach ($number in $numbers) {
        $decimal = [string]$number
        if ([string]::IsNullOrWhiteSpace($decimal) -or $decimal -notmatch '\A[0-9]+\z') {
            throw "FactorDB download returned a non-decimal value: '$decimal'. Request decimal=true."
        }
        if ($ExactDigits -and $decimal.Length -ne $RequestedDigits) {
            throw "FactorDB returned a $($decimal.Length)-digit value for an exact $RequestedDigits-digit request."
        }

        $rows.Add([PSCustomObject][ordered]@{
            table  = $Table
            digits = $decimal.Length
            number = $decimal
        })
    }

    return @($rows.ToArray())
}



function Get-FactorDbId {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Number
    )

    return Invoke-FactorDbRpc -Method 'get_id' -Params @{
        expr = $Number
        create = $false
    }
}

function Get-FactorDbContributions {
    [CmdletBinding()]
    param(
        [ValidateRange(0, 100000)]
        [int]$Skip = 0,

        [ValidateRange(1, 1000)]
        [int]$Limit = 100
    )

    return Invoke-FactorDbRpc -Method 'contributions' -Params @{
        skip = $Skip
        limit = $Limit
    }
}

function Test-FactorDbFactorList {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Number,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Factors
    )

    $remaining = [System.Numerics.BigInteger]::Parse(
        $Number,
        [Globalization.CultureInfo]::InvariantCulture
    )
    $firstFactor = $true

    foreach ($factorText in $Factors) {
        if ($factorText -notmatch '^[0-9]+$') {
            throw "Factor is not a decimal integer: '$factorText'."
        }

        $factor = [System.Numerics.BigInteger]::Parse(
            $factorText,
            [Globalization.CultureInfo]::InvariantCulture
        )
        if ($factor -le [System.Numerics.BigInteger]::One -or $factor -gt $remaining -or ($firstFactor -and $factor -eq $remaining)) {
            throw "Factor is outside the valid nontrivial range for the remaining cofactor: $factorText."
        }

        $remainder = [System.Numerics.BigInteger]::Zero
        $quotient = [System.Numerics.BigInteger]::DivRem($remaining, $factor, [ref]$remainder)
        if (-not $remainder.IsZero) {
            throw "Factor $factorText does not divide the remaining cofactor."
        }
        $remaining = $quotient
        $firstFactor = $false
    }

    return [PSCustomObject][ordered]@{
        number = $Number
        factors = @($Factors)
        remaining_cofactor = $remaining.ToString([Globalization.CultureInfo]::InvariantCulture)
        complete = $remaining.IsOne
        factor_count = $Factors.Count
    }
}

function Submit-FactorDbFactors {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Number,

        [Parameter(Mandatory)]
        [ValidateNotNullOrEmpty()]
        [string[]]$Factors,

        [switch]$Credit
    )

    $verification = Test-FactorDbFactorList -Number $Number -Factors $Factors
    $params = @{
        target = @{ expr = $Number }
        factors = @($Factors)
        credit = [bool]$Credit
    }

    $response = Invoke-FactorDbRpc -Method 'report_factors' -Params $params
    return [PSCustomObject][ordered]@{
        verification = $verification
        response = $response
    }
}

function Submit-FactorDbEcmFind {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Factor,

        [ValidateRange(0, 3)]
        [int]$Param = 1,

        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9]+$')]
        [string]$Sigma,

        [Parameter(Mandatory)]
        [ValidateRange(1, 1000000000)]
        [long]$B1,

        [ValidateRange(0, 1000000000000)]
        [long]$B2 = 0
    )

    if ($Factor.Length -lt 25 -or $Factor.Length -gt 100) {
        throw "FactorDB ECM finds require a 25- to 100-digit prime factor; got $($Factor.Length) digits."
    }

    $factorInfo = Get-FactorDbId -Number $Factor
    $identity = Get-FactorDbProperty -InputObject $factorInfo -Name 'id'
    $kind = [string](Get-FactorDbProperty -InputObject $identity -Name 'kind')
    $fidValue = Get-FactorDbProperty -InputObject $identity -Name 'fid'
    $factorStatus = [string](Get-FactorDbProperty -InputObject $factorInfo -Name 'status')

    if ($kind -ne 'stored' -or $null -eq $fidValue) {
        throw "FactorDB did not return a stored factor ID for $Factor."
    }
    if ($factorStatus -notin @('P', 'PRP')) {
        throw "FactorDB status '$factorStatus' is not prime/PRP for ECM factor $Factor."
    }

    $params = @{
        id = [long]$fidValue
        method = 'ecm'
        param = $Param
        sigma = $Sigma
        b1 = $B1.ToString([Globalization.CultureInfo]::InvariantCulture)
    }
    if ($B2 -gt 0) {
        $params['b2'] = $B2.ToString([Globalization.CultureInfo]::InvariantCulture)
    }

    $response = Invoke-FactorDbRpc -Method 'report_ecm' -Params $params
    return [PSCustomObject][ordered]@{
        factor = $Factor
        factor_id = [long]$fidValue
        factor_status = $factorStatus
        param = $Param
        sigma = $Sigma
        b1 = $B1
        b2 = if ($B2 -gt 0) { $B2 } else { $null }
        response = $response
    }
}

Export-ModuleMember -Function ConvertFrom-FactorDbSequenceViewFrontier, ConvertFrom-FactorDbWalkListing, ConvertTo-FactorDbWireTarget, Get-FactorDbProperty, Get-FactorTables, Get-FactorFamily, Get-FactorDownload, Get-FactorDbSequences, Get-FactorDbSequenceStatus, Get-FactorDbSequenceView, Get-FactorDbSequenceTerms, Invoke-FactorDbSequenceExtension, Set-FactorDbSequenceTracking, Get-FactorDbSequenceEnds, ConvertFrom-FactorDbSequenceEnds, ConvertFrom-FactorDbSequenceListing, Get-FactorNumberDetails, ConvertFrom-FactorDownload, Select-FactorTableFrontiers, Get-FactorDbId, Get-FactorDbContributions, Test-FactorDbFactorList, Submit-FactorDbFactors, Submit-FactorDbEcmFind
