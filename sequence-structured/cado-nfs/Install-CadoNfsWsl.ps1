[CmdletBinding()]
param(
    [ValidateRange(1, 16)]
    [int]$BuildJobs = 8
)

$ErrorActionPreference = 'Stop'

$wsl = Get-Command 'wsl.exe' -ErrorAction SilentlyContinue
if ($null -eq $wsl) {
    throw 'wsl.exe was not found. Install WSL2 first with: wsl --install -d Ubuntu-24.04'
}

$installScript = Join-Path $PSScriptRoot 'install-cado-nfs-wsl.sh'
$wslInstallScript = (& wsl.exe --exec wslpath -a $installScript).Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($wslInstallScript)) {
    throw 'Could not translate the installer path into WSL. Check that a default WSL2 distribution is installed.'
}

Write-Host 'Installing and building official CADO-NFS in the default WSL2 distribution.' -ForegroundColor Cyan
Write-Host "Build jobs: $BuildJobs"
Write-Host 'The installer uses sudo for apt packages and stores the source/build under ~/src/cado-nfs in the Linux filesystem.'
& wsl.exe --exec env "CADO_BUILD_JOBS=$BuildJobs" bash $wslInstallScript

if ($LASTEXITCODE -ne 0) {
    throw "CADO-NFS installation failed in WSL (exit code $LASTEXITCODE)."
}
