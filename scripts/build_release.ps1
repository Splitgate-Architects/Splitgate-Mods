<#
.SYNOPSIS
    Builds a clean, ready-to-play Splitgate Reborn release ZIP and SHA256SUMS.txt.
.DESCRIPTION
    Packages the Publish/ repository files together with dwmapi.dll and the
    patched ue4ss/UE4SS.dll from the live Win64 folder into dist/.
    Excludes runtime logs, personal stats, and copyrighted music/image assets.
#>
param(
    [string]$Version = "1.0.0",
    [string]$Win64Dir = "e:\Modding\Unreal Engine\Games\Splitgate 2\PortalWars2\Binaries\Win64"
)

$ErrorActionPreference = "Stop"
$RepoRoot = Split-Path -Parent $PSScriptRoot
$DistDir  = Join-Path $RepoRoot "dist"
$StageDir = Join-Path $DistDir "stage"
$ZipName  = "Splitgate-Reborn-v$Version.zip"
$ZipPath  = Join-Path $DistDir $ZipName

if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
if (Test-Path $ZipPath)  { Remove-Item $ZipPath -Force }
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

# 1. Copy clean ue4ss folder from Publish/
Copy-Item (Join-Path $RepoRoot "ue4ss") (Join-Path $StageDir "ue4ss") -Recurse -Force

# 2. Copy MIT-licensed RE-UE4SS binaries from Win64 (if present)
$DwmapiSrc = Join-Path $Win64Dir "dwmapi.dll"
$Ue4ssSrc  = Join-Path $Win64Dir "ue4ss\UE4SS.dll"
if (Test-Path $DwmapiSrc) {
    Copy-Item $DwmapiSrc (Join-Path $StageDir "dwmapi.dll") -Force
} else {
    Write-Warning "dwmapi.dll not found at $DwmapiSrc"
}
if (Test-Path $Ue4ssSrc) {
    Copy-Item $Ue4ssSrc (Join-Path $StageDir "ue4ss\UE4SS.dll") -Force
} else {
    Write-Warning "UE4SS.dll not found at $Ue4ssSrc"
}

# 3. Copy licenses & README into release root
Copy-Item (Join-Path $RepoRoot "LICENSE") (Join-Path $StageDir "LICENSE") -Force
Copy-Item (Join-Path $RepoRoot "THIRD_PARTY_LICENSES.md") (Join-Path $StageDir "THIRD_PARTY_LICENSES.md") -Force
Copy-Item (Join-Path $RepoRoot "README.md") (Join-Path $StageDir "README.md") -Force

# 4. Create ZIP archive
Compress-Archive -Path "$StageDir\*" -DestinationPath $ZipPath -CompressionLevel Optimal

# 5. Generate SHA256SUMS.txt for the ZIP and all DLLs
$HashTargets = @($ZipPath)
$HashTargets += Get-ChildItem -Path $StageDir -Recurse -Filter "*.dll" | Select-Object -ExpandProperty FullName

$SumLines = foreach ($file in $HashTargets) {
    $h = (Get-FileHash -Algorithm SHA256 -Path $file).Hash.ToLower()
    $rel = if ($file -eq $ZipPath) { $ZipName } else { $file.Substring($StageDir.Length + 1).Replace("\", "/") }
    "$h  $rel"
}
$SumPath = Join-Path $DistDir "SHA256SUMS.txt"
$SumLines | Set-Content -Path $SumPath -Encoding UTF8

Remove-Item $StageDir -Recurse -Force
Write-Host "Release built: $ZipPath"
Write-Host "Checksums:     $SumPath"
