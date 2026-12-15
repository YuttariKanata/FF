[CmdletBinding()]
param(
    [string]$Path = $PSScriptRoot
)

$ErrorActionPreference = 'Stop'
$sourceFiles = Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File | Sort-Object Name

if ($sourceFiles.Count -eq 0) {
    throw "No PowerShell scripts found in $Path."
}

$failed = [System.Collections.Generic.List[object]]::new()

foreach ($file in $sourceFiles) {
    $tokens = $null
    $parseErrors = $null

    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $file.FullName,
        [ref]$tokens,
        [ref]$parseErrors
    )

    if ($parseErrors.Count -gt 0) {
        Write-Host "FAIL $($file.Name)" -ForegroundColor Red
        foreach ($errorItem in $parseErrors) {
            Write-Host ("  {0}:{1}: {2}" -f $errorItem.Extent.StartLineNumber, $errorItem.Extent.StartColumnNumber, $errorItem.Message)
        }
        $failed.Add($file.Name)
    }
    else {
        Write-Host "OK   $($file.Name)" -ForegroundColor Green
    }
}

if ($failed.Count -gt 0) {
    throw "PowerShell parser found errors in: $($failed -join ', ')"
}

Write-Host "All $($sourceFiles.Count) scripts parsed successfully." -ForegroundColor Green
