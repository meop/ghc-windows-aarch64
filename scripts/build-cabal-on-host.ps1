# cabal publishes no Windows AArch64 build, so an x64 cabal.exe drives the
# first build under emulation; every compile runs on the native GHC.
param(
    [Parameter(Mandatory)] [string] $Ghc,
    [Parameter(Mandatory)] [string] $Work,
    [Parameter(Mandatory)] [string] $CabalVersion,
    [Parameter(Mandatory)] [string] $CabalSha256,
    # Hackage can lag the binary releases.
    [Parameter(Mandatory)] [string] $BuildVersion,
    # A GHC development snapshot ships boot libraries newer than released
    # packages' bounds allow.
    [string] $AllowNewer = 'base,ghc-prim,ghc-bignum,template-haskell,containers,time,deepseq,bytestring,text,directory,filepath,process,Win32,array,os-string,file-io,stm,mtl,transformers,parsec,exceptions,binary,semaphore-compat',
    # GHC's utils/hsc2hs; the Hackage release (0.68.10) lacks Windows AArch64.
    [Parameter(Mandatory)] [string] $Hsc2hsArchive,
    # Directory of <package>-<version>.patch files.
    [Parameter(Mandatory)] [string] $PatchesDir,
    [int] $Jobs = 2
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$failed = 0

function Check([string] $name, [scriptblock] $body) {
    $start = Get-Date
    try {
        $detail = & $body
        "PASS  $name  $detail  ($([math]::Round(((Get-Date) - $start).TotalMinutes, 1)) min)"
    } catch {
        "FAIL  $name  $($_.Exception.Message)"
        $script:failed++
    }
}

function Get-PEMachine([string] $path) {
    $b = [IO.File]::ReadAllBytes((Resolve-Path $path).ProviderPath)
    $pe = [BitConverter]::ToInt32($b, 0x3C)
    '0x{0:X4}' -f [BitConverter]::ToUInt16($b, $pe + 4)
}

function Invoke-Logged([string] $log, [string] $exe, [string[]] $argv) {
    $path = Join-Path $Work "logs\$log.log"
    # Collect first: piping no output to Set-Content creates no file.
    $out = @(& $exe @argv 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    Set-Content -Encoding utf8 -Path $path -Value $out
    if ($code -ne 0) {
        throw "exit $code (see $log.log):`n$((Get-Content $path | Select-Object -Last 15) -join "`n")"
    }
    Get-Content $path
}

New-Item -ItemType Directory -Force (Join-Path $Work 'logs'), (Join-Path $Work 'x64'), (Join-Path $Work 'bin') | Out-Null
# GHC-built tools (hsc2hs among them) write files in the console code page;
# over SSH that is a legacy one, where non-ASCII source fails to encode.
chcp.com 65001 | Out-Null
[Console]::OutputEncoding = [Text.Encoding]::UTF8

# Leaves the user's own %APPDATA%\cabal alone.
$env:CABAL_DIR = Join-Path $Work 'cabal-dir'

"ghc: $Ghc ($(& $Ghc --numeric-version), $(Get-PEMachine $Ghc))"

$zip = Join-Path $Work "cabal-install-$CabalVersion-x86_64-mingw64.zip"
$x64Cabal = Join-Path $Work 'x64\cabal.exe'
Check "x64 cabal $CabalVersion (emulated)" {
    if (-not (Test-Path $zip)) {
        Invoke-WebRequest "https://downloads.haskell.org/~cabal/cabal-install-$CabalVersion/cabal-install-$CabalVersion-x86_64-mingw64.zip" -OutFile $zip
    }
    $hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
    if ($hash -ne $CabalSha256) { throw "sha256 $hash, expected $CabalSha256" }
    Expand-Archive -Force $zip (Join-Path $Work 'x64')
    "$(& $x64Cabal --numeric-version), $(Get-PEMachine $x64Cabal)"
}

Check 'cabal update' { Invoke-Logged 'cabal-update' $x64Cabal @('update') | Select-Object -Last 1 }

# Packages with build-type Configure need a POSIX sh; Git for Windows has one.
$gitSh = Join-Path $env:ProgramFiles 'Git\usr\bin'
if (Test-Path (Join-Path $gitSh 'sh.exe')) { $env:PATH = "$env:PATH;$gitSh" }

# A project, so the workarounds can apply. GHC master no longer exposes
# ghc-bignum the way hashable expects.
$project = Join-Path $Work 'project'
Check "cabal get cabal-install-$BuildVersion" {
    if (Test-Path $project) { Remove-Item -Recurse -Force $project }
    New-Item -ItemType Directory -Force (Join-Path $project 'hsc2hs') | Out-Null
    Push-Location $project
    try { Invoke-Logged 'cabal-get' $x64Cabal @('get', "cabal-install-$BuildVersion") | Out-Null } finally { Pop-Location }
    tar -xzf $Hsc2hsArchive -C (Join-Path $project 'hsc2hs')
    if ($LASTEXITCODE -ne 0) { throw "tar failed: $LASTEXITCODE" }
    function Write-Project([string[]] $patchedDirs, [string[]] $extraConstraints) {
        @(
            "packages: cabal-install-$BuildVersion/ hsc2hs/ $(($patchedDirs | ForEach-Object { "$_/" }) -join ' ')"
            "allow-newer: $AllowNewer"
            # tar 0.6 uses OsPath quasiquotes, which need Template Haskell and so the RTS linker.
            'constraints: tar < 0.6'
            $extraConstraints
            'package hashable'
            '  ghc-options: -package ghc-bignum'
        ) | Set-Content -Encoding utf8 (Join-Path $project 'cabal.project')
    }
    Write-Project @() @()
    Push-Location $project
    try {
        Invoke-Logged 'plan' $x64Cabal @('build', 'exe:cabal', '--dry-run', "--with-compiler=$Ghc") | Out-Null
        $plan = Get-Content (Join-Path $project 'dist-newstyle\cache\plan.json') -Raw | ConvertFrom-Json
    } finally { Pop-Location }
    $inPlan = @{}
    $plan.'install-plan' | ForEach-Object { $inPlan[$_.'pkg-name'] = $_.'pkg-version' }

    # A patched copy is a local package and forces its version, so a patch
    # applies only if its version solves on its own.
    $patched = @()
    $patchConstraints = @()
    foreach ($patch in Get-ChildItem $PatchesDir -Filter '*.patch') {
        if ($patch.BaseName -notmatch '^(.+)-([0-9][0-9.]*)$') {
            "patched: $($patch.Name) does not name a version; skipped"
            continue
        }
        $name = $Matches[1]; $ver = $Matches[2]
        if (-not $inPlan.ContainsKey($name)) {
            "patched: $name is not in the plan; skipped"
            continue
        }
        if ($inPlan[$name] -eq $ver) {
            "patched: $name-$ver already the plan's pick"
        } else {
            Push-Location $project
            try {
                try {
                    Invoke-Logged "probe-$name-$ver" $x64Cabal @(
                        'build', 'exe:cabal', '--dry-run', "--with-compiler=$Ghc",
                        "--constraint=$name==$ver"
                    ) | Out-Null
                } catch {
                    "patched: solver cannot pick $name-$ver for this build; skipped"
                    continue
                }
                $probe = Get-Content (Join-Path $project 'dist-newstyle\cache\plan.json') -Raw | ConvertFrom-Json
            } finally { Pop-Location }
            $picked = @($probe.'install-plan' | Where-Object { $_.'pkg-name' -eq $name })[0].'pkg-version'
            if ($picked -ne $ver) {
                "patched: solver needs $name-$picked, patch is for $ver; skipped"
                continue
            }
        }
        $patchConstraints += "constraints: $name ==$ver"
        Push-Location $project
        try { Invoke-Logged "cabal-get-$name-$ver" $x64Cabal @('get', "$name-$ver") | Out-Null } finally { Pop-Location }
        Push-Location (Join-Path $project "$name-$ver")
        try { Invoke-Logged "patch-$name-$ver" 'git' @('apply', '-p1', $patch.FullName) | Out-Null } finally { Pop-Location }
        $patched += "$name-$ver"
    }
    Write-Project $patched $patchConstraints
    "patched (in the plan): $(if ($patched) { $patched -join ', ' } else { 'none' })"
}

function Build-Cabal([string] $log, [string] $cabal, [string] $installDir) {
    Push-Location $project
    try {
        Invoke-Logged $log $cabal @(
            'install', 'exe:cabal', "--with-compiler=$Ghc", "-j$Jobs",
            '--install-method=copy', '--overwrite-policy=always', "--installdir=$installDir"
        ) | Out-Null
    } finally { Pop-Location }
    $m = Get-PEMachine (Join-Path $installDir 'cabal.exe')
    if ($m -ne '0xAA64') { throw "cabal.exe is $m" }
    "cabal.exe $m"
}

$nativeCabal = Join-Path $Work 'bin\cabal.exe'
Check 'build cabal-install with x64 cabal and AArch64 GHC' { Build-Cabal 'build-cabal-1' $x64Cabal (Join-Path $Work 'bin') }
Check 'native cabal --version' { (Invoke-Logged 'native-version' $nativeCabal @('--version')) -join ' ' }
Check 'native cabal rebuilds cabal-install' { Build-Cabal 'build-cabal-2' $nativeCabal (Join-Path $Work 'bin-selfhost') }

if ($failed) { "$failed check(s) failed"; exit 1 }
"native cabal: $nativeCabal"
'all checks passed'
