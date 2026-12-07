<#
.SYNOPSIS
    Packages the self-contained Windows x64 qemu-virtio runtime, detached debug
    symbols, matching upstream + patch source archive, MSYS2 UCRT64 copyleft
    source archive (gpgv-verified), and SHA256SUMS.txt.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [string]$RepoDir,
    [Parameter(Mandatory)] [string]$VirglRepo,
    [Parameter(Mandatory)] [string]$StagedQemuDir,
    [Parameter(Mandatory)] [string]$Msys2,
    [Parameter(Mandatory)] [string]$OutDir,
    [Parameter(Mandatory)] [string]$TempRoot,
    [Parameter(Mandatory)] [string]$ReleaseId,
    [Parameter(Mandatory)] [string]$FullCommit,
    [Parameter(Mandatory)] [string]$VirglCommit,
    [string]$Channel = 'alpha',
    [string]$UpstreamRepo = 'lemon-casino/vgpu',
    [string]$Mirror = 'https://repo.msys2.org/mingw/sources'
)

$ErrorActionPreference = 'Stop'

$ucrtBin  = Join-Path $Msys2 'ucrt64\bin'
$ucrtShare = Join-Path $Msys2 'ucrt64\share'
$localDb  = Join-Path $Msys2 'var\lib\pacman\local'
$bash     = Join-Path $Msys2 'usr\bin\bash.exe'
$objdump  = Join-Path $ucrtBin 'objdump.exe'
$objcopy  = Join-Path $ucrtBin 'objcopy.exe'
$zstd     = Join-Path $Msys2 'usr\bin\zstd.exe'
if (-not (Test-Path -LiteralPath $zstd)) { $zstd = Join-Path $ucrtBin 'zstd.exe' }

foreach ($req in @($ucrtBin, $localDb, $bash, $objdump, $objcopy, $zstd)) {
    if (-not (Test-Path -LiteralPath $req)) { throw "Required build tool/path missing: $req" }
}

function Write-Utf8([string]$Path, [string]$Text) {
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $Path))
    [IO.File]::WriteAllText($Path, $Text.Replace("`r`n", "`n"), [Text.UTF8Encoding]::new($false))
}

function To-MsysPath([string]$WinPath) {
    $p = $WinPath -replace '\\', '/'
    if ($p -match '^([A-Za-z]):(.*)$') { return '/' + $Matches[1].ToLower() + $Matches[2] }
    return $p
}

function Get-Sha256([string]$Path) {
    return (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
}

function Pack-TarZst([string]$StageParent, [string]$FolderName, [string]$OutArchive, [int]$Level = 12) {
    $tar = Join-Path $TempRoot "$FolderName.tar"
    if (Test-Path -LiteralPath $tar) { Remove-Item -LiteralPath $tar -Force }
    & tar.exe -cf $tar -C $StageParent $FolderName
    if ($LASTEXITCODE -ne 0) { throw "tar.exe failed for $FolderName ($LASTEXITCODE)" }
    & $zstd -T0 "-$Level" -q -f $tar -o $OutArchive
    if ($LASTEXITCODE -ne 0) { throw "zstd failed for $FolderName ($LASTEXITCODE)" }
    Remove-Item -LiteralPath $tar -Force
}

function Read-PacmanDesc([string]$PkgDir) {
    $file = Join-Path $PkgDir 'desc'
    $fields = @{}
    $key = $null
    foreach ($line in Get-Content -LiteralPath $file) {
        if ($line -match '^%(\w+)%$') { $key = $Matches[1]; $fields[$key] = @(); continue }
        if ($key -and $line -ne '') { $fields[$key] += $line }
    }
    return $fields
}

function Test-NeedsCopyleftSource([string[]]$Licenses) {
    foreach ($entry in $Licenses) {
        if ($entry -like 'documentation:*') { continue }
        $expr = $entry -replace '^spdx:', ''
        $alternatives = $expr -split '\s+OR\s+'
        $allCopyleft = $true
        foreach ($alt in $alternatives) {
            if ($alt -notmatch 'GPL|MPL') { $allCopyleft = $false }
        }
        if ($allCopyleft) { return $true }
    }
    return $false
}

New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$bundleName  = "qemu-virtio-win-x64-$ReleaseId"
$symbolsName = "qemu-virtio-symbols-$ReleaseId"
$srcName     = "qemu-virtio-src-$ReleaseId"
$msysSrcName = "qemu-virtio-msys2-src-$ReleaseId"

$stageRoot   = Join-Path $TempRoot "virtio-stage-$ReleaseId"
if (Test-Path -LiteralPath $stageRoot) { Remove-Item -Recurse -Force -LiteralPath $stageRoot }
$bundleDir   = Join-Path $stageRoot $bundleName
$symbolsDir  = Join-Path $stageRoot $symbolsName
$qemuBinDst  = Join-Path $bundleDir 'qemu\bin'
$qemuShareDst = Join-Path $bundleDir 'qemu\share'
New-Item -ItemType Directory -Force -Path $qemuBinDst, $qemuShareDst, $symbolsDir | Out-Null

# ── 1. Stage QEMU + libvirglrenderer binaries & split debug symbols ──
$stagedExe = Get-ChildItem -LiteralPath $StagedQemuDir -Recurse -Filter 'qemu-system-x86_64.exe' | Select-Object -First 1
if (-not $stagedExe) { throw "qemu-system-x86_64.exe not found under $StagedQemuDir" }
$qemuRoot = Split-Path -Parent (Split-Path -Parent $stagedExe.FullName)
$biosFile = Get-ChildItem -LiteralPath $qemuRoot -Recurse -Filter 'bios-256k.bin' | Select-Object -First 1
if (-not $biosFile) { throw "bios-256k.bin not found under $qemuRoot" }
$shareSrc = Split-Path -Parent $biosFile.FullName

# Copy x64 share data (drop unused non-x86 EDK2 blobs).
Copy-Item -Path (Join-Path $shareSrc '*') -Destination $qemuShareDst -Recurse -Force
Get-ChildItem -LiteralPath $qemuShareDst -Recurse -File | Where-Object {
    $_.Name -match '^edk2-(arm|aarch64|riscv64|loongarch64)-(code|vars)\.fd$' -or
    $_.Name -match '^\d+-edk2-(arm|aarch64|riscv64|loongarch64)\.json$'
} | Remove-Item -Force

# Split symbols & strip main binaries.
$splitTargets = @(
    @{ Src = (Join-Path $qemuRoot 'bin\qemu-system-x86_64.exe'); Rel = 'qemu/bin/qemu-system-x86_64.exe' },
    @{ Src = (Join-Path $qemuRoot 'bin\qemu-img.exe');           Rel = 'qemu/bin/qemu-img.exe' },
    @{ Src = (Join-Path $ucrtBin  'libvirglrenderer-1.dll');     Rel = 'qemu/bin/libvirglrenderer-1.dll' }
)
foreach ($t in $splitTargets) {
    if (-not (Test-Path -LiteralPath $t.Src)) { throw "Missing built binary: $($t.Src)" }
    $dst = Join-Path $bundleDir ($t.Rel.Replace('/', '\'))
    $dbg = Join-Path $symbolsDir ($t.Rel.Replace('/', '\') + '.debug')
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dst))
    [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dbg))
    & $objcopy --only-keep-debug $t.Src $dbg
    if ($LASTEXITCODE -ne 0) { throw "objcopy --only-keep-debug failed for $($t.Src)" }
    & $objcopy --strip-debug "--add-gnu-debuglink=$dbg" $t.Src $dst
    if ($LASTEXITCODE -ne 0) { throw "objcopy --strip-debug failed for $($t.Src)" }
}

# MSYS2 SDL2 is sdl2-compat, which loads SDL3.dll dynamically via LoadLibrary in DllMain.
$sdl3 = Join-Path $ucrtBin 'SDL3.dll'
if (Test-Path -LiteralPath $sdl3) {
    Copy-Item -LiteralPath $sdl3 -Destination (Join-Path $qemuBinDst 'SDL3.dll') -Force
}

# ── 2. Recursively collect UCRT64 DLL dependencies ──
$ucrtMap = @{}
foreach ($f in Get-ChildItem -LiteralPath $ucrtBin -Filter '*.dll' -File) {
    $ucrtMap[$f.Name.ToLowerInvariant()] = $f.FullName
}
$queue = [Collections.Generic.Queue[string]]::new()
foreach ($f in Get-ChildItem -LiteralPath $qemuBinDst -File | Where-Object { $_.Extension -in '.exe', '.dll' }) {
    $queue.Enqueue($f.FullName)
}
$seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$bundledDlls = [Collections.Generic.List[string]]::new()
while ($queue.Count -gt 0) {
    $cur = $queue.Dequeue()
    $base = [IO.Path]::GetFileName($cur)
    if (-not $seen.Add($base)) { continue }
    $out = & $objdump -p $cur 2>$null
    foreach ($line in $out) {
        if ($line -match '^\s*DLL Name:\s*(\S+)') {
            $dep = $Matches[1].ToLowerInvariant()
            if ($ucrtMap.ContainsKey($dep)) {
                $srcDll = $ucrtMap[$dep]
                $dstDll = Join-Path $qemuBinDst ([IO.Path]::GetFileName($srcDll))
                if (-not (Test-Path -LiteralPath $dstDll)) {
                    Copy-Item -LiteralPath $srcDll -Destination $dstDll
                    $bundledDlls.Add([IO.Path]::GetFileName($dstDll))
                }
                if (-not $seen.Contains([IO.Path]::GetFileName($dstDll))) {
                    $queue.Enqueue($dstDll)
                }
            }
        }
    }
}
Write-Host ("Bundled {0} UCRT64 DLLs (plus libvirglrenderer-1.dll / SDL3.dll)" -f $bundledDlls.Count)

# ── 3. Map every bundled UCRT64 DLL to its owning MSYS2 pacman package ──
$fileToPkg = @{}
$pkgMeta   = @{}
foreach ($dir in Get-ChildItem -LiteralPath $localDb -Directory) {
    $filesPath = Join-Path $dir.FullName 'files'
    $descPath  = Join-Path $dir.FullName 'desc'
    if (-not (Test-Path -LiteralPath $filesPath) -or -not (Test-Path -LiteralPath $descPath)) { continue }
    $d = Read-PacmanDesc $dir.FullName
    $name = $d['NAME'][0]
    $ver  = $d['VERSION'][0]
    $base = $d['BASE'][0]
    $lics = @($d['LICENSE'])
    $pkgMeta[$name] = [pscustomobject]@{ Name = $name; Version = $ver; Base = $base; Licenses = $lics }
    foreach ($line in Get-Content -LiteralPath $filesPath) {
        if ($line -match '^ucrt64/bin/([^/]+\.dll)$') {
            $fileToPkg[$Matches[1].ToLowerInvariant()] = $name
        }
    }
}

$usedPkgs = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$dllRows = [Collections.Generic.List[string]]::new()
foreach ($dll in (Get-ChildItem -LiteralPath $qemuBinDst -Filter '*.dll' -File | Sort-Object Name)) {
    $k = $dll.Name.ToLowerInvariant()
    if ($k -eq 'libvirglrenderer-1.dll') {
        $dllRows.Add("$($dll.Name)`t(built from winq-emu-virglrenderer@$VirglCommit)")
        continue
    }
    if ($fileToPkg.ContainsKey($k)) {
        $pn = $fileToPkg[$k]
        [void]$usedPkgs.Add($pn)
        $pm = $pkgMeta[$pn]
        $dllRows.Add("$($dll.Name)`t$($pm.Name) $($pm.Version)")
    } else {
        throw "Unowned DLL in qemu/bin (cannot verify license/source compliance): $($dll.Name)"
    }
}

$pkgLines = @($usedPkgs | Sort-Object | ForEach-Object { "$($_) $($pkgMeta[$_].Version)" })
$msysPackagesText = @(
    "# MSYS2 UCRT64 DLLs bundled in $bundleName",
    ($dllRows -join "`n"),
    "",
    "# Packages",
    ($pkgLines -join "`n"),
    ""
) -join "`n"
Write-Utf8 (Join-Path $bundleDir 'MSYS2-PACKAGES.txt') $msysPackagesText

# ── 4. Copy NOTICE.md, licenses/, and patches/ ──
Copy-Item -LiteralPath (Join-Path $RepoDir 'packaging\windows-virtio\NOTICE.md') -Destination (Join-Path $bundleDir 'NOTICE.md') -Force
$licRoot = Join-Path $bundleDir 'licenses'
New-Item -ItemType Directory -Force -Path (Join-Path $licRoot 'qemu'), (Join-Path $licRoot 'virglrenderer'), (Join-Path $licRoot 'msys2') | Out-Null
foreach ($qLic in @('COPYING', 'COPYING.LIB', 'LICENSE')) {
    $src = Join-Path $RepoDir "vendor\qemu\$qLic"
    if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $licRoot "qemu\$qLic") -Force }
}
foreach ($vLic in @('COPYING', 'LICENSE')) {
    $src = Join-Path $VirglRepo $vLic
    if (Test-Path -LiteralPath $src) { Copy-Item -LiteralPath $src -Destination (Join-Path $licRoot "virglrenderer\$vLic") -Force }
}
$msysLicBase = Join-Path $ucrtShare 'licenses'
if (Test-Path -LiteralPath $msysLicBase) {
    foreach ($pn in ($usedPkgs | Sort-Object)) {
        $shortPkg = $pn -replace '^mingw-w64-ucrt-x86_64-', ''
        foreach ($cand in @($shortPkg, $pn, ($pkgMeta[$pn].Base -replace '^mingw-w64-', ''))) {
            $srcLic = Join-Path $msysLicBase $cand
            if (Test-Path -LiteralPath $srcLic) {
                $dstLic = Join-Path $licRoot "msys2\$shortPkg"
                if (-not (Test-Path -LiteralPath $dstLic)) {
                    Copy-Item -LiteralPath $srcLic -Destination $dstLic -Recurse -Force
                }
                break
            }
        }
    }
}

$patchRecords = [Collections.Generic.List[object]]::new()
$patchDstRoot = Join-Path $bundleDir 'patches'
New-Item -ItemType Directory -Force -Path $patchDstRoot | Out-Null
foreach ($target in @('qemu', 'virglrenderer')) {
    $pDir = Join-Path $RepoDir "packaging\windows-virtio\patches\$target"
    if (-not (Test-Path -LiteralPath $pDir)) { continue }
    $dstSub = Join-Path $patchDstRoot $target
    New-Item -ItemType Directory -Force -Path $dstSub | Out-Null
    foreach ($pf in (Get-ChildItem -LiteralPath $pDir -Filter '*.patch' -File | Sort-Object Name)) {
        Copy-Item -LiteralPath $pf.FullName -Destination (Join-Path $dstSub $pf.Name) -Force
        $patchRecords.Add([ordered]@{
            name   = "$target/$($pf.Name)"
            target = if ($target -eq 'qemu') { 'vendor/qemu' } else { 'winq-emu-virglrenderer' }
            sha256 = (Get-Sha256 $pf.FullName)
        })
    }
}

# ── 5. Write Schema-2 manifest.json ──
$qemuVerOut = & (Join-Path $qemuBinDst 'qemu-system-x86_64.exe') --version 2>&1 | Select-Object -First 1
$qemuVer = if ($qemuVerOut -match 'version\s+(\S+)') { $Matches[1] } else { 'unknown' }
$allFiles = @(Get-ChildItem -LiteralPath $bundleDir -Recurse -File)
$dllCount = @($allFiles | Where-Object { $_.Extension -ieq '.dll' }).Count
$rawBytes = [int64](($allFiles | Measure-Object -Property Length -Sum).Sum)
$shaMap = [ordered]@{}
foreach ($t in $splitTargets) {
    $fp = Join-Path $bundleDir ($t.Rel.Replace('/', '\'))
    $shaMap[$t.Rel] = Get-Sha256 $fp
}

$manifest = [ordered]@{
    schema_version      = 2
    name                = $bundleName
    kind                = 'qemu-virtio'
    runtime_api         = '1.0.0'
    origin              = 'official'
    publisher           = 'Lemon-UNR'
    license             = 'GPL-2.0-only AND MIT'
    platform            = 'windows-x64'
    upstream_repo       = $UpstreamRepo
    commit              = $ReleaseId
    full_commit         = $FullCommit
    vendor_qemu_commit  = $FullCommit
    virglrenderer_commit = $VirglCommit
    qemu_version        = $qemuVer
    channel             = $Channel
    built_at            = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
    source_package      = "$srcName.tar.zst"
    msys2_source_package = "$msysSrcName.tar.zst"
    symbols_package     = "$symbolsName.tar.zst"
    file_count          = $allFiles.Count
    dll_count           = $dllCount
    raw_bytes           = $rawBytes
    capabilities        = @(
        'virtio-gpu-virgl',
        'virtio-gpu-venus',
        'virtio-gpu-blob-hostmem',
        'ovmf-x64',
        'win32-native-aio',
        'win32-clipboard',
        'win32-vm-icon',
        'win10-startup-ipis'
    )
    patches             = @($patchRecords.ToArray())
    sha256              = $shaMap
}
Write-Utf8 (Join-Path $bundleDir 'manifest.json') (($manifest | ConvertTo-Json -Depth 8) + "`n")

# ── 6. Pack main bundle & symbols archive ──
$bundleArchive  = Join-Path $OutDir "$bundleName.tar.zst"
$symbolsArchive = Join-Path $OutDir "$symbolsName.tar.zst"
Pack-TarZst $stageRoot $bundleName $bundleArchive 12
Pack-TarZst $stageRoot $symbolsName $symbolsArchive 12

# ── 7. Pack upstream source archive (vendor/qemu + winq-emu-virglrenderer + patches) ──
$srcStageParent = Join-Path $TempRoot "virtio-src-stage-$ReleaseId"
if (Test-Path -LiteralPath $srcStageParent) { Remove-Item -Recurse -Force -LiteralPath $srcStageParent }
$srcDir = Join-Path $srcStageParent $srcName
New-Item -ItemType Directory -Force -Path $srcDir | Out-Null

# Export clean unpatched upstream git archives directly (preserves POSIX symlinks without extracting on Windows).
$qemuSrcTar = Join-Path $TempRoot 'vendor-qemu.tar'
git -c safe.directory=* -C $RepoDir archive --format=tar --prefix=vendor/qemu/ HEAD:vendor/qemu -o $qemuSrcTar
if ($LASTEXITCODE -ne 0) { throw 'git archive vendor/qemu failed' }
& $zstd -T0 -9 -q -f $qemuSrcTar -o (Join-Path $srcDir 'vendor-qemu.tar.zst')
if ($LASTEXITCODE -ne 0) { throw 'zstd vendor-qemu failed' }
Remove-Item -LiteralPath $qemuSrcTar -Force

$virglSrcTar = Join-Path $TempRoot 'winq-emu-virglrenderer.tar'
git -c safe.directory=* -C $VirglRepo archive --format=tar --prefix=winq-emu-virglrenderer/ HEAD -o $virglSrcTar
if ($LASTEXITCODE -ne 0) { throw 'git archive winq-emu-virglrenderer failed' }
& $zstd -T0 -9 -q -f $virglSrcTar -o (Join-Path $srcDir 'winq-emu-virglrenderer.tar.zst')
if ($LASTEXITCODE -ne 0) { throw 'zstd winq-emu-virglrenderer failed' }
Remove-Item -LiteralPath $virglSrcTar -Force

Copy-Item -LiteralPath (Join-Path $RepoDir 'packaging\windows-virtio') -Destination (Join-Path $srcDir 'packaging\windows-virtio') -Recurse -Force
Write-Utf8 (Join-Path $srcDir 'REBUILD.md') @"
# Rebuilding $bundleName

- **Repo**: https://github.com/$UpstreamRepo @ ``$FullCommit``
- **virglrenderer**: https://github.com/cmspam/winq-emu-virglrenderer @ ``$VirglCommit``
- **Toolchain**: MSYS2 UCRT64 (gcc, meson, ninja, pkgconf, SDL2, libepoxy, vulkan-loader, glib2, pixman, libslirp, gnutls, libusb, usbredir, spice-protocol, dtc, zstd)

## Steps
1. Extract ``winq-emu-virglrenderer.tar.zst``, apply ``packaging/windows-virtio/patches/virglrenderer/*.patch`` inside ``winq-emu-virglrenderer/``, build and install with ``meson setup builddir --prefix=/ucrt64 --buildtype=release -Dvenus=true -Dvideo=true -Dtests=false && ninja -C builddir install``.
2. Extract ``vendor-qemu.tar.zst`` (extracts into ``vendor/qemu/``), apply ``packaging/windows-virtio/patches/qemu/*.patch`` from the parent directory (patch paths begin with ``vendor/qemu/``), optionally copy ``packaging/windows-virtio/icons/qemu-virtio.ico`` to ``vendor/qemu/pc-bios/qemu-nsis.ico``, configure ``vendor/qemu/configure`` with ``--target-list=x86_64-softmmu --disable-reims-vgpu --enable-whpx --enable-opengl --enable-virglrenderer --enable-sdl --disable-gtk --enable-slirp --enable-spice-protocol --enable-libusb --enable-usb-redir --enable-gnutls --disable-guest-agent --disable-docs --disable-tests --disable-plugins``, and build with ``ninja``.
"@
$srcArchive = Join-Path $OutDir "$srcName.tar.zst"
Pack-TarZst $srcStageParent $srcName $srcArchive 3
Remove-Item -Recurse -Force -LiteralPath $srcStageParent

# ── 8. Pack MSYS2 copyleft sources with gpgv signature verification ──
$needed = @(
    $usedPkgs | ForEach-Object { $pkgMeta[$_] } |
    Where-Object { Test-NeedsCopyleftSource $_.Licenses } |
    Sort-Object Base, Version -Unique
)
Write-Host ("==> {0} of {1} MSYS2 packages require copyleft source" -f $needed.Count, $usedPkgs.Count)

$msysCache = Join-Path $TempRoot 'msys2-src-cache'
$msysStageParent = Join-Path $TempRoot "virtio-msys2-stage-$ReleaseId"
if (Test-Path -LiteralPath $msysStageParent) { Remove-Item -Recurse -Force -LiteralPath $msysStageParent }
$msysDir = Join-Path $msysStageParent $msysSrcName
New-Item -ItemType Directory -Force -Path $msysCache, (Join-Path $msysDir 'sources') | Out-Null

foreach ($p in $needed) {
    $file = "$($p.Base)-$($p.Version).src.tar.zst"
    foreach ($f in @($file, "$file.sig")) {
        $dest = Join-Path $msysCache $f
        if (-not (Test-Path -LiteralPath $dest)) {
            Write-Host "    downloading $f"
            Invoke-WebRequest -Uri "$Mirror/$f" -OutFile "$dest.part" -UserAgent 'lemon-unr-packager'
            Move-Item -LiteralPath "$dest.part" -Destination $dest -Force
        }
    }
    $mCache = To-MsysPath $msysCache
    $verify = & $bash -lc "LC_ALL=C gpgv --keyring /etc/pacman.d/gnupg/pubring.gpg '$mCache/$file.sig' '$mCache/$file' 2>&1"
    if ($LASTEXITCODE -ne 0) { throw "gpgv signature check failed for ${file}:`n$verify" }
    Copy-Item -LiteralPath (Join-Path $msysCache $file) -Destination (Join-Path $msysDir 'sources')
    Copy-Item -LiteralPath (Join-Path $msysCache "$file.sig") -Destination (Join-Path $msysDir 'sources')
}

$msysRows = foreach ($pn in ($usedPkgs | Sort-Object)) {
    $pm = $pkgMeta[$pn]
    $lic = ($pm.Licenses -join '; ') -replace '\|', '/'
    $needs = Test-NeedsCopyleftSource $pm.Licenses
    $srcCol = if ($needs) { "``sources/$($pm.Base)-$($pm.Version).src.tar.zst``" } else { '— (permissive; license in runtime licenses/)' }
    "| ``$($pm.Name -replace '^mingw-w64-ucrt-x86_64-', '')`` | $($pm.Version) | $lic | $srcCol |"
}
Write-Utf8 (Join-Path $msysDir 'README.md') @"
# MSYS2 UCRT64 package sources for $bundleName

Contains unmodified official MSYS2 source archives (``.src.tar.zst`` + ``.sig``,
gpgv-verified against the MSYS2 keyring) for every copyleft MSYS2 package whose
DLLs are bundled in ``qemu/bin/``.

| Package | Version | License | Source |
| :-- | :-- | :-- | :-- |
$($msysRows -join "`n")
"@
$msysSrcArchive = Join-Path $OutDir "$msysSrcName.tar.zst"
Pack-TarZst $msysStageParent $msysSrcName $msysSrcArchive 3
Remove-Item -Recurse -Force -LiteralPath $msysStageParent
Remove-Item -Recurse -Force -LiteralPath $stageRoot

# ── 9. Write unified SHA256SUMS.txt ──
$sumLines = foreach ($a in @($bundleArchive, $symbolsArchive, $srcArchive, $msysSrcArchive)) {
    "$(Get-Sha256 $a)  $(Split-Path -Leaf $a)"
}
Write-Utf8 (Join-Path $OutDir 'SHA256SUMS.txt') (($sumLines -join "`n") + "`n")

Write-Host '=== Packed qemu-virtio release assets ==='
foreach ($a in @($bundleArchive, $symbolsArchive, $srcArchive, $msysSrcArchive)) {
    Write-Host ("  {0,-48} {1,6:N1} MB" -f (Split-Path -Leaf $a), ((Get-Item $a).Length / 1MB))
}
