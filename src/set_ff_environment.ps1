[CmdletBinding()]
param(
    [ValidateRange(1, 16)]
    [int]$Threads = 8
)

$ErrorActionPreference = 'Stop'

Write-Host '[1/5] Resolving repository paths...' -ForegroundColor Cyan
$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$paths = [ordered]@{
    FF_ROOT         = $root
    FF_SRC_DIR      = Join-Path $root 'src'
    FF_DATA_DIR     = Join-Path $root 'data'
    FF_LOGS_DIR     = Join-Path $root 'logs'
    FF_RESULTS_DIR  = Join-Path $root 'results'
    FF_TOOLS_DIR    = Join-Path $root 'tools'
    FF_YAFU_DIR     = Join-Path $root 'tools\yafu'
    FF_YAFU_EXE     = Join-Path $root 'tools\yafu\yafu-windows-avx2.exe'
    FF_GNFS_DIR     = Join-Path $root 'tools\yafu\gnfs'
    FF_YAFU_INI     = Join-Path $root 'yafu.ini'
    FF_ECM_DIR      = Join-Path $root 'tools\gmpecm'
    FF_ECM_EXE      = Join-Path $root 'tools\gmpecm\ecm-zen3.exe'
    FF_THREADS      = [string]$Threads
}

Write-Host '[2/5] Checking required tools...' -ForegroundColor Cyan
$requiredFiles = @(
    $paths.FF_YAFU_EXE,
    $paths.FF_YAFU_INI,
    $paths.FF_ECM_EXE,
    (Join-Path $paths.FF_GNFS_DIR 'gnfs-lasieve4I11e.exe')
)
foreach ($path in $requiredFiles) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
        throw "Required FF file is missing: $path"
    }
}
if (-not (Test-Path -LiteralPath $paths.FF_GNFS_DIR -PathType Container)) {
    throw "GNFS directory is missing: $($paths.FF_GNFS_DIR)"
}

Write-Host '[3/5] Creating data, logs and results directories...' -ForegroundColor Cyan
foreach ($name in @('FF_DATA_DIR', 'FF_LOGS_DIR', 'FF_RESULTS_DIR')) {
    New-Item -ItemType Directory -Force -Path $paths[$name] | Out-Null
}

Write-Host '[4/5] Updating the current user's environment variables...' -ForegroundColor Cyan
# Write all values directly to HKCU\Environment. This avoids invoking the
# .NET User-scope setter repeatedly (which may broadcast a settings-change
# notification for every individual variable).
$registryKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey('Environment')
if ($null -eq $registryKey) {
    throw 'Could not open HKCU\Environment for writing.'
}

try {
    foreach ($name in $paths.Keys) {
        $registryKey.SetValue(
            [string]$name,
            [string]$paths[$name],
            [Microsoft.Win32.RegistryValueKind]::String
        )

        # Make the new value immediately available in this PowerShell process.
        [Environment]::SetEnvironmentVariable(
            [string]$name,
            [string]$paths[$name],
            [EnvironmentVariableTarget]::Process
        )
    }
}
finally {
    $registryKey.Dispose()
}

Write-Host '[5/5] Finalizing environment setup...' -ForegroundColor Cyan
Write-Host 'Persistent values were written to HKCU\Environment.'
Write-Host 'This PowerShell process has also received the values.'
Write-Host 'Other already-running applications must be restarted to inherit them.'
Write-Host ''
Write-Host 'FF environment configured.' -ForegroundColor Green
Write-Host "Repository: $root"
Write-Host "Default YAFU threads: $Threads"
Write-Host ''

$display = foreach ($name in $paths.Keys) {
    [PSCustomObject]@{
        Name  = $name
        Value = [string]$paths[$name]
    }
}
$display | Format-Table -AutoSize

Set-Location -LiteralPath $root
Write-Host "Working directory: $((Get-Location).Path)" -ForegroundColor Green
