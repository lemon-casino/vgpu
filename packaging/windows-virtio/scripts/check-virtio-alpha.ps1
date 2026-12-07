<#
.SYNOPSIS
    Alpha entry gate for qemu-virtio Windows x64 runtime release assets.
    Verifies SHA256SUMS.txt, archive extraction, manifest.json provenance and
    file hashes, compliance files, and clean-PATH QEMU + qemu-img smoke checks.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$OutDir,
    [Parameter(Mandatory)] [string]$ReleaseId,
    [Parameter(Mandatory)] [string]$Zstd,
    [string]$TempRoot = $env:RUNNER_TEMP
)

$ErrorActionPreference = 'Stop'

$bundleName  = "qemu-virtio-win-x64-$ReleaseId"
$expectedAssets = @(
    "$bundleName.tar.zst",
    "qemu-virtio-symbols-$ReleaseId.tar.zst",
    "qemu-virtio-src-$ReleaseId.tar.zst",
    "qemu-virtio-msys2-src-$ReleaseId.tar.zst"
)

# ── 1. Verify SHA256SUMS.txt covers every asset ──
$sumsPath = Join-Path $OutDir 'SHA256SUMS.txt'
if (-not (Test-Path -LiteralPath $sumsPath)) { throw "Missing $sumsPath" }
$sumMap = @{}
foreach ($line in Get-Content -LiteralPath $sumsPath) {
    if ($line -match '^([0-9a-fA-F]{64})\s+(\S+)$') {
        $sumMap[$Matches[2]] = $Matches[1].ToLowerInvariant()
    }
}
foreach ($asset in $expectedAssets) {
    $fp = Join-Path $OutDir $asset
    if (-not (Test-Path -LiteralPath $fp)) { throw "Missing expected release asset: $fp" }
    if (-not $sumMap.ContainsKey($asset)) { throw "SHA256SUMS.txt missing entry for $asset" }
    $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $fp).Hash.ToLowerInvariant()
    if ($actual -ne $sumMap[$asset]) {
        throw "SHA256 mismatch for ${asset}: expected $($sumMap[$asset]), got $actual"
    }
    Write-Host "  OK SHA256: $asset"
}

# ── 2. Unpack main archive into clean temp dir ──
$unpackRoot = Join-Path $TempRoot "virtio-gate-$ReleaseId"
if (Test-Path -LiteralPath $unpackRoot) { Remove-Item -Recurse -Force -LiteralPath $unpackRoot }
New-Item -ItemType Directory -Force -Path $unpackRoot | Out-Null

$tarPath = Join-Path $unpackRoot "$bundleName.tar"
& $Zstd -d -q -f (Join-Path $OutDir "$bundleName.tar.zst") -o $tarPath
if ($LASTEXITCODE -ne 0) { throw "zstd decompress failed ($LASTEXITCODE)" }
& tar.exe -xf $tarPath -C $unpackRoot
if ($LASTEXITCODE -ne 0) { throw "tar extract failed ($LASTEXITCODE)" }
Remove-Item -LiteralPath $tarPath -Force

$bundle = Join-Path $unpackRoot $bundleName
foreach ($req in @('manifest.json', 'NOTICE.md', 'MSYS2-PACKAGES.txt', 'licenses', 'patches', 'qemu\share\edk2-x86_64-code.fd', 'qemu\share\bios-256k.bin')) {
    if (-not (Test-Path -LiteralPath (Join-Path $bundle $req))) {
        throw "Bundle missing required file/dir: $req"
    }
}

$m = Get-Content -Raw -LiteralPath (Join-Path $bundle 'manifest.json') | ConvertFrom-Json
if ($m.kind -ne 'qemu-virtio') { throw "Unexpected manifest.kind: $($m.kind)" }
if ($m.runtime_api -ne '1.0.0') { throw "Unexpected manifest.runtime_api: $($m.runtime_api)" }
if ($m.origin -ne 'official') { throw "Unexpected manifest.origin: $($m.origin)" }
foreach ($cap in @('virtio-gpu-virgl', 'virtio-gpu-venus', 'virtio-gpu-blob-hostmem', 'ovmf-x64', 'win32-native-aio', 'win32-clipboard')) {
    if ($cap -notin @($m.capabilities)) { throw "Manifest missing capability: $cap" }
}
foreach ($prop in $m.sha256.PSObject.Properties) {
    $fp = Join-Path $bundle ($prop.Name.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $fp)) { throw "Manifest hashed file missing: $($prop.Name)" }
    $got = (Get-FileHash -Algorithm SHA256 -LiteralPath $fp).Hash.ToLowerInvariant()
    if ($got -ne $prop.Value.ToLowerInvariant()) {
        throw "Manifest SHA256 mismatch for $($prop.Name)"
    }
    Write-Host "  OK manifest hash: $($prop.Name)"
}

# ── 3. Clean-PATH self-contained smoke tests ──
$qemuBin   = Join-Path $bundle 'qemu\bin'
$qemu      = Join-Path $qemuBin 'qemu-system-x86_64.exe'
$qimg      = Join-Path $qemuBin 'qemu-img.exe'
$cleanPath = "$qemuBin;$env:SystemRoot\System32;$env:SystemRoot"

function Invoke-Bounded([string]$Exe, [string[]]$ArgList, [int]$TimeoutMs = 30000) {
    $psi = [Diagnostics.ProcessStartInfo]::new()
    $psi.FileName = $Exe
    $psi.WorkingDirectory = $qemuBin
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.Environment['PATH'] = $cleanPath
    foreach ($a in $ArgList) { [void]$psi.ArgumentList.Add($a) }
    $p = [Diagnostics.Process]::Start($psi)
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill($true) } catch {}
        throw "Timed out after ${TimeoutMs}ms: $Exe $($ArgList -join ' ')"
    }
    $out = $outTask.GetAwaiter().GetResult()
    $err = $errTask.GetAwaiter().GetResult()
    if ($p.ExitCode -ne 0) {
        throw "Command failed ($($p.ExitCode)): $Exe $($ArgList -join ' ')`nSTDOUT:`n$out`nSTDERR:`n$err"
    }
    return "$out`n$err"
}

Write-Host (Invoke-Bounded $qemu @('--version')).Trim()

$devs = Invoke-Bounded $qemu @('-display', 'none', '-device', 'help')
foreach ($d in @('virtio-vga-gl', 'virtio-gpu-gl-pci', 'virtio-tablet-pci', 'virtio-sound-pci')) {
    if ($devs -notmatch [regex]::Escape($d)) { throw "Missing device: $d" }
    Write-Host "  OK device: $d"
}

$chdevs = Invoke-Bounded $qemu @('-display', 'none', '-chardev', 'help')
if ($chdevs -notmatch 'qemu-vdagent') { throw 'Missing chardev: qemu-vdagent' }
Write-Host '  OK chardev: qemu-vdagent'

$props = Invoke-Bounded $qemu @('-display', 'none', '-device', 'virtio-vga-gl,help')
foreach ($p in @('venus=', 'blob=', 'hostmem=')) {
    if ($props -notmatch [regex]::Escape($p)) { throw "Missing virtio-vga-gl property: $p" }
}
Write-Host '  OK virtio-vga-gl properties (venus/blob/hostmem)'

$disp = Invoke-Bounded $qemu @('-display', 'help')
if ($disp -notmatch '(?m)^\s*sdl\s*$') { throw 'Missing SDL display backend' }
Write-Host '  OK display: sdl'

$probeDisk = Join-Path $unpackRoot 'probe.qcow2'
[void](Invoke-Bounded $qimg @('create', '-f', 'qcow2', $probeDisk, '64M'))
[void](Invoke-Bounded $qimg @('info', $probeDisk))
Write-Host '  OK qemu-img create/info'

Remove-Item -Recurse -Force -LiteralPath $unpackRoot
Write-Host "Alpha entry gate PASSED for $bundleName" -ForegroundColor Green
