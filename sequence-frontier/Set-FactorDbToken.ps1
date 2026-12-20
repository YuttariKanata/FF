[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'

if ([Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
    throw 'This helper stores the token with Windows DPAPI and must run on Windows.'
}

$credential = Get-Credential -Message 'Enter your FactorDB account credentials. The password is sent only to FactorDB over HTTPS.'
if ($null -eq $credential) {
    throw 'No credentials were supplied.'
}

$bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($credential.Password)
try {
    $password = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
    $request = @{
        jsonrpc = '2.0'
        id = 1
        method = 'login'
        params = @{
            user = $credential.UserName
            pass = $password
        }
    }
    $body = $request | ConvertTo-Json -Depth 8 -Compress
    $response = Invoke-RestMethod -Uri 'https://factordb.com/rpc' -Method Post -ContentType 'application/json' -UserAgent 'FF-FactorDB-Sweep/1.0' -Body $body -TimeoutSec 60

    if ($null -ne $response.error) {
        throw "FactorDB login failed: $($response.error.message)"
    }
    if ($null -eq $response.result -or -not [bool]$response.result.ok -or [string]::IsNullOrWhiteSpace([string]$response.result.token)) {
        $message = if ($null -ne $response.result.error) { [string]$response.result.error } else { 'FactorDB did not return an API token.' }
        throw "FactorDB login failed: $message"
    }

    $token = [string]$response.result.token
    $secureToken = ConvertTo-SecureString -String $token -AsPlainText -Force
    $encryptedToken = ConvertFrom-SecureString -SecureString $secureToken

    $tokenDirectory = Join-Path $env:LOCALAPPDATA 'FF'
    New-Item -ItemType Directory -Force -Path $tokenDirectory | Out-Null
    $tokenPath = Join-Path $tokenDirectory 'factordb-token.dpapi'
    [IO.File]::WriteAllText($tokenPath, $encryptedToken, [Text.Encoding]::ASCII)

    $secureToken.Dispose()
    Write-Host "FactorDB API token saved with Windows DPAPI: $tokenPath" -ForegroundColor Green
    Write-Host "Signed in as $($response.result.fullname) (uid $($response.result.uid))."
    Write-Host 'The token is not written to the repository or printed.'
}
finally {
    [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
    $password = $null
    $token = $null
    if ($null -ne $credential.Password) {
        $credential.Password.Dispose()
    }
}
