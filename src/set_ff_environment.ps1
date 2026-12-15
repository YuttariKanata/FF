[CmdletBinding()]
param(
    [ValidateRange(1, 16)]
    [int]$Threads = 8
)

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$paths = [ordered]@{
    FF_ROOT        = $root
    FF_SRC_DIR     = Join-Path $root 'src'
    FF_DATA_DIR    = Join-Path $root 'data'
    FF_LOGS_DIR    = Join-Path $root 'logs'
    FF_RESULTS_DIR = Join-Path $root 'results'
    FF_TOOLS_DIR   = Join-Path $root 'tools'
    FF_YAFU_DIR    = Join-Path $root 'tools\yafu'
    FF_YAFU_EXE    = Join-Path $root 'tools\yafu\yafu-windows-avx2.exe'
    FF_GNFS_DIR    = Join-Path $root 'tools\yafu\gnfs'
    FF_YAFU_INI    = Join-Path $root 'yafu.ini'
    FF_ECM_DIR     = Join-Path $root 'tools\gmpecm'
    FF_ECM_EXE     = Join-Path $root 'tools\gmpecm\ecm-zen3.exe'
}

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

foreach ($name in @('FF_DATA_DIR', 'FF_LOGS_DIR', 'FF_RESULTS_DIR')) {
    New-Item -ItemType Directory -Force -Path $paths[$name] | Out-Null
}

foreach ($name in $paths.Keys) {
    [Environment]::SetEnvironmentVariable($name, [string]$paths[$name], 'User')
    [Environment]::SetEnvironmentVariable($name, [string]$paths[$name], 'Process')
}

[Environment]::SetEnvironmentVariable('FF_THREADS', [string]$Threads, 'User')
[Environment]::SetEnvironmentVariable('FF_THREADS', [string]$Threads, 'Process')

Write-Host 'FF environment configured for the current user and this PowerShell process.' -ForegroundColor Green
Write-Host "Repository: $root"
Write-Host "Default YAFU threads: $Threads"
Write-Host ''
Get-ChildItem Env:FF_* | Sort-Object Name | Format-Table Name, Value -AutoSize

Set-Location $root
