[CmdletBinding()]
param(
    [switch]$PersistUser
)

$ErrorActionPreference = 'Stop'

$root = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path

$paths = [ordered]@{
    FF_ROOT                = $root
    FF_SRC_DIR             = Join-Path $root 'src'
    FF_DATA_DIR            = Join-Path $root 'data'
    FF_LOGS_DIR            = Join-Path $root 'logs'
    FF_RESULTS_DIR         = Join-Path $root 'results'
    FF_TOOLS_DIR           = Join-Path $root 'tools'
    FF_YAFU_DIR            = Join-Path $root 'tools\yafu'
    FF_YAFU_EXE            = Join-Path $root 'tools\yafu\yafu-windows-avx2.exe'
    FF_YAFU_INI            = Join-Path $root 'yafu.ini'
    FF_GNFS_DIR            = Join-Path $root 'tools\yafu\gnfs'
    FF_ECM_DIR             = Join-Path $root 'tools\gmpecm'
    FF_ECM_EXE             = Join-Path $root 'tools\gmpecm\ecm-zen3.exe'
    FF_DEFAULT_THREADS     = '8'
    FF_DEFAULT_FACTOR_PLAN = 'light'
    FF_NFS_SECONDS         = '1800'
    FF_ECM_B1              = '250000'
    FF_ECM_CURVES          = '25'
    FF_FACTORD_DB_RPC      = 'https://factordb.com/rpc'
}

foreach ($name in @('FF_DATA_DIR', 'FF_LOGS_DIR', 'FF_RESULTS_DIR')) {
    New-Item -ItemType Directory -Force -Path $paths[$name] | Out-Null
}

foreach ($name in @('FF_YAFU_EXE', 'FF_YAFU_INI', 'FF_ECM_EXE')) {
    if (-not (Test-Path -LiteralPath $paths[$name] -PathType Leaf)) {
        throw "Required file not found: $($paths[$name])"
    }
}

if (-not (Test-Path -LiteralPath $paths.FF_GNFS_DIR -PathType Container)) {
    throw "GGNFS directory not found: $($paths.FF_GNFS_DIR)"
}

foreach ($name in $paths.Keys) {
    [Environment]::SetEnvironmentVariable($name, [string]$paths[$name], 'Process')

    if ($PersistUser) {
        [Environment]::SetEnvironmentVariable($name, [string]$paths[$name], 'User')
    }
}

Write-Host "FF environment initialized: $root" -ForegroundColor Green
Get-ChildItem Env:FF_* | Sort-Object Name | Format-Table Name, Value -AutoSize

if ($PersistUser) {
    Write-Host 'User-level environment variables were updated.' -ForegroundColor Green
}
