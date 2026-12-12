# Runs GHC's testsuite through the make driver (testsuite/mk/test.mk) against an installed GHC, with MSYS2's make and sh.
#
# Writes $Work\logs\testsuite.log, summary.txt, junit.xml, perf-metrics.tsv, timeline.tsv and state.txt. The last line
# of state.txt is "finished: <reason>" unless the process itself is killed.
#
# Exit code: make's if it ran; otherwise 10 refused (low disk at start), 11 aborted (low disk during the run), 12 commit
# mismatch, 13 other error.
param(
    [string] $Archive = '',                      # tar.gz of the test tree; not needed with -NoExtract
    [Parameter(Mandatory)] [string] $Work,
    [Parameter(Mandatory)] [string] $Msys2,      # e.g. C:\msys64
    [int] $Speed = 2,                            # 2 fast, 1 normal, 0 slow
    [int] $Threads = 4,
    [string] $Only = '',                         # space-separated test names
    [string] $Python = (Join-Path $HOME '.local\bin\python.exe'),
    [switch] $NoExtract,                         # reuse an already-extracted $Work\src
    [string] $Tools = '',                        # zip of test tool exes, extracted into <tree>\inplace\bin
    [string] $ExpectTree = '',                   # commit the test tree must be (prefix match)
    [string] $ExpectGhc = '',                    # commit the compiler must be (prefix match)
    [string] $Ghc = '',                          # ghc.exe to test; default: the only install\ghc-* dir
    [double] $MinFreeGB = 15,
    [double] $AbortFreeGB = 5,
    [int] $LogEveryMinutes = 10,
    [int] $ProcessMemoryMB = 4096,               # per-process commit cap; 0 = none. concprog001 commits up to 2.5 GB
    [switch] $NoTimeline,                        # no -v3, no timeline.tsv
    [switch] $NoIservSweep,                      # do not delete finished ghc*_tmp_*\*.iserv files during the run
    [string] $Make = ''                          # extra make variables, e.g. 'WAY=optllvm'
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$tarExe = 'C:\Windows\System32\tar.exe'
# MSYS2's usr\bin has a file named `cmd`, which a bare `cmd` can resolve to.
$cmdExe = Join-Path $env:SystemRoot 'System32\cmd.exe'
$logs = Join-Path $Work 'logs'
New-Item -ItemType Directory -Force $logs | Out-Null
$state = Join-Path $logs 'state.txt'
function State([string] $s) {
    $line = "$((Get-Date).ToUniversalTime().ToString('u')) $s"
    $line | Add-Content -Encoding utf8 $state
    Write-Host $line
}

$drive = New-Object IO.DriveInfo ([IO.Path]::GetPathRoot((Resolve-Path $Work).ProviderPath))
function FreeGB { [math]::Round($drive.AvailableFreeSpace / 1GB, 2) }
function MsysPath([string] $p) { '/' + $p.Substring(0, 1).ToLower() + ($p.Substring(2) -replace '\\', '/') }
function MsysGhcTmpCount {
    @(Get-ChildItem (Join-Path $Msys2 'tmp') -Directory -Filter 'ghc*_tmp_*' -ErrorAction SilentlyContinue).Count
}
function Same-Commit([string] $a, [string] $b) {
    $a = $a.Trim().ToLower(); $b = $b.Trim().ToLower()
    $a.Length -ge 7 -and $b.Length -ge 7 -and ($a.StartsWith($b) -or $b.StartsWith($a))
}
# The newest *.run directory is the test started last.
function LatestTest([string] $tests) {
    try {
        $d = Get-ChildItem $tests -Recurse -Directory -Filter '*.run' -ErrorAction SilentlyContinue |
             Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($d) { $d.Name -replace '\.run$', '' } else { '-' }
    } catch { '-' }
}
function KillTree([int] $id) { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $id *> $null }
function SweepStragglers {
    Get-CimInstance Win32_Process | Where-Object {
        $_.ProcessId -ne $PID -and ($_.ExecutablePath -like "$Work\*" -or
            ($_.CommandLine -and $_.CommandLine -like "*$Work\src*"))
    } | ForEach-Object {
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
        State "swept straggler $($_.ProcessId) $($_.Name)" | Out-Null
    }
}

# GHC deletes its temp files before it stops the external interpreter, and a running .exe cannot be deleted, so every
# such test leaves a 27.5 MiB ghc<pid>_tmp_*\*.iserv behind.
$script:sweepFiles = 0; $script:sweepBytes = [long] 0; $script:sweepDirs = 0; $script:sweepErrorLogged = $false
function IservSweep([string] $tmp) {
    try {
        $live = New-Object 'System.Collections.Generic.HashSet[int]'
        foreach ($p in [Diagnostics.Process]::GetProcesses()) { [void] $live.Add($p.Id); $p.Dispose() }
        $files = 0; $bytes = [long] 0; $dirs = 0
        $young = (Get-Date).ToUniversalTime().AddMinutes(-3)
        foreach ($d in @(Get-ChildItem -LiteralPath $tmp -Directory -Filter 'ghc*_tmp_*' -Force -ErrorAction SilentlyContinue)) {
            $owner = 0
            if ($d.Name -notmatch '^ghc(\d+)_tmp_' -or -not [int]::TryParse($Matches[1], [ref] $owner)) { continue }
            if ($live.Contains($owner)) { continue }   # GHC links the iserv early but starts it at the first splice
            foreach ($f in @(Get-ChildItem -LiteralPath $d.FullName -File -Filter '*.iserv' -Force -ErrorAction SilentlyContinue)) {
                if ($f.Extension -ne '.iserv') { continue }
                $len = $f.Length
                try { [IO.File]::Delete($f.FullName) } catch { }   # still running
                if (-not [IO.File]::Exists($f.FullName)) { $files++; $bytes += $len }
            }
            if ($d.CreationTimeUtc -lt $young -and @(Get-ChildItem -LiteralPath $d.FullName -Force -ErrorAction SilentlyContinue).Count -eq 0) {
                try { [IO.Directory]::Delete($d.FullName, $false); $dirs++ } catch { }
            }
        }
        $script:sweepFiles += $files; $script:sweepBytes += $bytes; $script:sweepDirs += $dirs
        if ($files -gt 0) {
            State "iserv-sweep: removed $files .iserv file(s), $([math]::Round($bytes / 1MB, 1)) MiB freed ($dirs empty ghc*_tmp_* dir(s) removed); run total so far $($script:sweepFiles) files, $([math]::Round($script:sweepBytes / 1MB, 1)) MiB" | Out-Null
        }
    } catch {
        if (-not $script:sweepErrorLogged) { $script:sweepErrorLogged = $true; State "iserv-sweep: error (logged once, the run goes on): $($_.Exception.Message)" | Out-Null }
    }
}

# A per-process commit limit, not a per-job one, so a runaway test fails alone. Jobs nest, so testsuite's timeout.exe,
# which puts its child in a job of its own, still works.
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

public sealed class RunnerJob : IDisposable
{
    const uint JOB_OBJECT_LIMIT_PROCESS_MEMORY = 0x100;
    const int JobObjectAssociateCompletionPortInformation = 7;
    const int JobObjectExtendedLimitInformation = 9;
    const uint JOB_OBJECT_MSG_PROCESS_MEMORY_LIMIT = 9;
    const uint CREATE_SUSPENDED = 0x4, CREATE_UNICODE_ENVIRONMENT = 0x400, CREATE_NO_WINDOW = 0x08000000;
    static readonly UIntPtr PortKey = new UIntPtr(1), StopKey = new UIntPtr(2);

    [StructLayout(LayoutKind.Sequential)]
    struct BASIC_LIMIT { public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags; public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass, SchedulingClass; }
    [StructLayout(LayoutKind.Sequential)]
    struct IO_COUNTERS { public ulong a, b, c, d, e, f; }
    [StructLayout(LayoutKind.Sequential)]
    struct EXT_LIMIT { public BASIC_LIMIT Basic; public IO_COUNTERS Io; public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed; }
    [StructLayout(LayoutKind.Sequential)]
    struct ASSOC_PORT { public UIntPtr CompletionKey; public IntPtr CompletionPort; }
    [StructLayout(LayoutKind.Sequential)]
    struct STARTUPINFO { public uint cb; public IntPtr lpReserved, lpDesktop, lpTitle; public uint dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags; public ushort wShowWindow, cbReserved2; public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError; }
    [StructLayout(LayoutKind.Sequential)]
    struct PROCESS_INFORMATION { public IntPtr hProcess, hThread; public uint dwProcessId, dwThreadId; }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObjectW(IntPtr attrs, string name);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int cls, ref EXT_LIMIT info, int len);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool SetInformationJobObject(IntPtr job, int cls, ref ASSOC_PORT info, int len);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool QueryInformationJobObject(IntPtr job, int cls, out EXT_LIMIT info, int len, IntPtr ret);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr proc);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateJobObject(IntPtr job, uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateIoCompletionPort(IntPtr file, IntPtr existing, UIntPtr key, uint threads);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetQueuedCompletionStatus(IntPtr port, out uint bytes, out UIntPtr key, out IntPtr overlapped, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool PostQueuedCompletionStatus(IntPtr port, uint bytes, UIntPtr key, IntPtr overlapped);
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)] static extern bool CreateProcessW(string app, StringBuilder cmd, IntPtr pa, IntPtr ta, bool inherit, uint flags, IntPtr env, string cwd, ref STARTUPINFO si, out PROCESS_INFORMATION pi);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll", SetLastError = true)] static extern uint WaitForSingleObject(IntPtr h, uint ms);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetExitCodeProcess(IntPtr proc, out uint code);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool TerminateProcess(IntPtr proc, uint code);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll")] static extern uint GetConsoleCP();

    readonly IntPtr job, port;
    readonly long limitBytes;
    readonly string logPath, timelinePath;
    IntPtr proc = IntPtr.Zero;
    Thread portThread, tailThread;
    readonly ManualResetEvent stopTail = new ManualResetEvent(false);
    readonly ConcurrentQueue<string> events = new ConcurrentQueue<string>();
    readonly HashSet<uint> seen = new HashSet<uint>();
    long timelineLines;
    bool disposed;

    public int Pid { get; private set; }
    public long LimitBytes { get { return limitBytes; } }
    public long TimelineLines { get { return Interlocked.Read(ref timelineLines); } }

    // limitMB 0: no limit. timelinePath null: no timeline.
    public RunnerJob(long limitMB, string logPath, string timelinePath)
    {
        limitBytes = limitMB * 1024L * 1024L;
        this.logPath = logPath; this.timelinePath = string.IsNullOrEmpty(timelinePath) ? null : timelinePath;
        job = CreateJobObjectW(IntPtr.Zero, null);
        if (job == IntPtr.Zero) throw new InvalidOperationException("CreateJobObject failed: " + Marshal.GetLastWin32Error());
        EXT_LIMIT ext = new EXT_LIMIT();
        if (limitBytes > 0)
        {
            ext.Basic.LimitFlags = JOB_OBJECT_LIMIT_PROCESS_MEMORY;
            ext.ProcessMemoryLimit = new UIntPtr((ulong)limitBytes);
        }
        if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, ref ext, Marshal.SizeOf(typeof(EXT_LIMIT))))
            throw new InvalidOperationException("SetInformationJobObject(limits) failed: " + Marshal.GetLastWin32Error());
        port = CreateIoCompletionPort(new IntPtr(-1), IntPtr.Zero, UIntPtr.Zero, 1);
        if (port == IntPtr.Zero) throw new InvalidOperationException("CreateIoCompletionPort failed: " + Marshal.GetLastWin32Error());
        ASSOC_PORT ap = new ASSOC_PORT(); ap.CompletionKey = PortKey; ap.CompletionPort = port;
        if (!SetInformationJobObject(job, JobObjectAssociateCompletionPortInformation, ref ap, Marshal.SizeOf(typeof(ASSOC_PORT))))
            throw new InvalidOperationException("SetInformationJobObject(port) failed: " + Marshal.GetLastWin32Error());
        portThread = new Thread(PortLoop); portThread.IsBackground = true; portThread.Start();
    }

    // Suspended until it is in the job, so every process it starts is in the job too.
    public int Start(string commandLine, string workDir)
    {
        STARTUPINFO si = new STARTUPINFO(); si.cb = (uint)Marshal.SizeOf(typeof(STARTUPINFO));
        PROCESS_INFORMATION pi;
        uint flags = CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT;
        if (GetConsoleCP() == 0) flags |= CREATE_NO_WINDOW;   // the caller has no console: do not pop one up
        if (!CreateProcessW(null, new StringBuilder(commandLine), IntPtr.Zero, IntPtr.Zero, true, flags, IntPtr.Zero, workDir, ref si, out pi))
            throw new InvalidOperationException("CreateProcess failed: " + Marshal.GetLastWin32Error());
        proc = pi.hProcess; Pid = (int)pi.dwProcessId;
        if (!AssignProcessToJobObject(job, proc))
        {
            int err = Marshal.GetLastWin32Error();
            TerminateProcess(proc, 1); CloseHandle(pi.hThread);
            throw new InvalidOperationException("AssignProcessToJobObject failed: " + err);
        }
        if (timelinePath != null) { tailThread = new Thread(TailLoop); tailThread.IsBackground = true; tailThread.Start(); }
        ResumeThread(pi.hThread);
        CloseHandle(pi.hThread);
        return Pid;
    }

    public bool WaitForExit(int ms) { return WaitForSingleObject(proc, (uint)ms) == 0; }
    public int ExitCode { get { uint c; if (!GetExitCodeProcess(proc, out c)) return -1; return unchecked((int)c); } }
    public void Kill() { TerminateJobObject(job, 1); }

    public long PeakProcessBytes
    {
        get { EXT_LIMIT e; if (!QueryInformationJobObject(job, JobObjectExtendedLimitInformation, out e, Marshal.SizeOf(typeof(EXT_LIMIT)), IntPtr.Zero)) return -1; return (long)(ulong)e.PeakProcessMemoryUsed; }
    }

    public string[] DrainEvents() { List<string> l = new List<string>(); string s; while (events.TryDequeue(out s)) l.Add(s); return l.ToArray(); }

    static string Now() { return DateTime.UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'"); }

    void PortLoop()
    {
        while (true)
        {
            uint msg; UIntPtr key; IntPtr ov;
            if (!GetQueuedCompletionStatus(port, out msg, out key, out ov, 0xFFFFFFFF)) { if (ov == IntPtr.Zero) return; continue; }
            if (key == StopKey) return;
            if (msg != JOB_OBJECT_MSG_PROCESS_MEMORY_LIMIT) continue;
            uint pid = (uint)ov.ToInt64();
            lock (seen) { if (!seen.Add(pid)) continue; if (seen.Count > 500) continue; }
            string what = "";
            try
            {
                using (Process p = Process.GetProcessById((int)pid))
                    what = " " + p.ProcessName + ", private commit now " + (p.PrivateMemorySize64 >> 20) + " MB";
            }
            catch (Exception) { what = " (already gone)"; }
            events.Enqueue(Now() + " process hit the per-process commit limit of " + (limitBytes >> 20) + " MB: pid " + pid + what);
        }
    }

    static readonly string[] Markers = { "=====> ", "*** ", "Wrong exit code", "Timeout happened" };

    void TailLoop()
    {
        long off = 0; string pending = "";
        using (StreamWriter w = new StreamWriter(new FileStream(timelinePath, FileMode.Create, FileAccess.Write, FileShare.ReadWrite | FileShare.Delete), new UTF8Encoding(false)))
        {
            bool last = false;
            while (true)
            {
                bool stop = stopTail.WaitOne(250);
                try
                {
                    using (FileStream fs = new FileStream(logPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
                    {
                        if (fs.Length < off) { off = 0; pending = ""; }
                        fs.Seek(off, SeekOrigin.Begin);
                        byte[] buf = new byte[1 << 20]; int n; string now = Now();
                        while ((n = fs.Read(buf, 0, buf.Length)) > 0)
                        {
                            off += n;
                            pending += Encoding.Latin1.GetString(buf, 0, n);
                            int nl;
                            while ((nl = pending.IndexOf('\n')) >= 0)
                            {
                                string line = pending.Substring(0, nl).TrimEnd('\r'); pending = pending.Substring(nl + 1);
                                foreach (string m in Markers)
                                    if (line.StartsWith(m, StringComparison.Ordinal)) { w.Write(now); w.Write('\t'); w.WriteLine(line); Interlocked.Increment(ref timelineLines); break; }
                            }
                        }
                    }
                    w.Flush();
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
                if (last) return;
                last = stop;   // one more pass after the stop request, to pick up the end of the log
            }
        }
    }

    public void Dispose()
    {
        if (disposed) return; disposed = true;
        stopTail.Set();
        if (tailThread != null) tailThread.Join(10000);
        PostQueuedCompletionStatus(port, 0, StopKey, IntPtr.Zero);
        portThread.Join(5000);
        if (proc != IntPtr.Zero) CloseHandle(proc);
        CloseHandle(port);
        CloseHandle(job);
    }
}
'@

$reason = ''        # set when the run ends for a reason other than an unexpected exception
$exitCode = 13
$runTmp = ''
$aborted = $false
$job = $null
try {
    State "started: Work=$Work Msys2=$Msys2 Speed=$Speed Threads=$Threads Only='$Only' NoExtract=$NoExtract Tools='$Tools' ExpectTree='$ExpectTree' ExpectGhc='$ExpectGhc' ProcessMemoryMB=$ProcessMemoryMB NoTimeline=$NoTimeline NoIservSweep=$NoIservSweep"

    # NoDefaultCurrentDirectoryInExePath makes cmd.exe skip the current directory when it looks for a program, which
    # breaks tests that run a bare program name through System.Process.shell.
    $noDefCwd = [Environment]::GetEnvironmentVariable('NoDefaultCurrentDirectoryInExePath')
    Remove-Item Env:NoDefaultCurrentDirectoryInExePath -ErrorAction SilentlyContinue
    State "env: SystemRoot=$env:SystemRoot COMSPEC=$env:COMSPEC PATHEXT=$env:PATHEXT NoDefaultCurrentDirectoryInExePath=$(if ($null -eq $noDefCwd) { '(unset)' } else { "'$noDefCwd' in the caller, removed for the run" }) (inherited; the runner only sets TMP/TEMP/TMPDIR, removes NoDefaultCurrentDirectoryInExePath, and adds MSYSTEM, CHERE_INVOKING, MSYS2_PATH_TYPE and TEST_HC; PATH only gets the pyshim dir in front, see the later PATH lines)"

    $free = FreeGB
    State "free-space: $free GB on $($drive.Name) at start (refuse below $MinFreeGB GB, abort below $AbortFreeGB GB)" | Out-Null
    if ($free -lt $MinFreeGB) { $reason = "refused: $free GB free on $($drive.Name), below $MinFreeGB GB"; $exitCode = 10; throw $reason }

    if (-not (Test-Path $tarExe)) { throw "missing $tarExe" }
    if (-not (Test-Path $Python)) { throw "python not found at $Python (pass -Python)" }
    $bash = Join-Path $Msys2 'usr\bin\bash.exe'
    if (-not (Test-Path $bash)) { throw "missing $bash" }

    $root0 = Join-Path $env:LOCALAPPDATA 'ghc-windows-aarch64-test'
    if ($Ghc) { $ghc = $Ghc } else {
        $dirs = @(Get-ChildItem (Join-Path $root0 'install') -Directory -Filter 'ghc-*' |
                  Where-Object { Test-Path (Join-Path $_.FullName 'bin\ghc.exe') })
        if ($dirs.Count -ne 1) { throw "expected exactly one install\ghc-* dir, found $($dirs.Count) ($($dirs.Name -join ', ')); pass -Ghc <path to ghc.exe>" }
        $ghc = Join-Path $dirs[0].FullName 'bin\ghc.exe'
    }
    $info = (& $ghc --info) -join "`n"
    $ghcCommit = if ($info -match '\("Project Git commit id","([^"]*)"\)') { $Matches[1] } else { '' }
    State "ghc $(& $ghc --numeric-version) at $ghc; Project Git commit id: '$ghcCommit'" | Out-Null
    if ($ExpectGhc -and -not (Same-Commit $ghcCommit $ExpectGhc)) {
        $reason = "commit mismatch: ghc is '$ghcCommit', expected '$ExpectGhc'"; $exitCode = 12; throw $reason
    }

    # The make driver never sets have_ncg, and takes debug_rts from every RTS way the install ships, not the way ghc runs.
    $haveNcg = $info -match '\("Have native code generator","YES"\)'
    $rtsInfo = (& $ghc +RTS --info) -join "`n"
    if ($rtsInfo -notmatch '\("RTS way",\s*"([^"]*)"\)') { throw 'no "RTS way" in the output of ghc +RTS --info' }
    $rtsWay = $Matches[1]
    $debugRts = $rtsWay -match 'debug'
    $extraOpts = "-e config.have_ncg=$(if ($haveNcg) { 'True' } else { 'False' }) -e config.debug_rts=$(if ($debugRts) { 'True' } else { 'False' })"
    # The make driver never sets have_llvm either; without it there are no llvm ways.
    $llc = Get-Command llc -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    $extraOpts += " -e config.have_llvm=$(if ($llc) { 'True' } else { 'False' })"
    State "coverage: llc $(if ($llc) { $llc.Source } else { not on PATH })" | Out-Null
    State "coverage: ghc --info Have native code generator=$(if ($haveNcg) { 'YES' } else { 'not YES' }); ghc +RTS --info RTS way='$rtsWay'; EXTRA_RUNTEST_OPTS='$extraOpts'" | Out-Null

    $src = Join-Path $Work 'src'
    if ($NoExtract) {
        if (-not (Test-Path $src)) { throw "-NoExtract but $src does not exist" }
        State "reusing extracted tree in $src" | Out-Null
    } else {
        if (-not $Archive) { throw '-Archive is required unless -NoExtract is given' }
        if (-not (Test-Path $Archive)) { throw "archive not found: $Archive" }
        if (Test-Path $src) { & $cmdExe /c rd /s /q $src }   # Remove-Item hangs on this tree
        New-Item -ItemType Directory -Force $src | Out-Null
        & $tarExe -xzf $Archive -C $src
        if ($LASTEXITCODE -ne 0) { throw "tar failed: $LASTEXITCODE" }
        State "unpacked $Archive with $tarExe" | Out-Null
    }
    $root = if (Test-Path (Join-Path $src 'testsuite-tree\testsuite\tests')) { Join-Path $src 'testsuite-tree' }
            elseif (Test-Path (Join-Path $src 'testsuite\tests')) { $src }
            else { throw "no testsuite\tests under $src (neither testsuite-tree\ nor top-level layout)" }
    $commitFile = Join-Path $root 'COMMIT'
    $treeCommit = if (Test-Path $commitFile) { (Get-Content $commitFile -TotalCount 1).Trim() } else { '' }
    State "test tree root $root; COMMIT: '$treeCommit'" | Out-Null
    if ($ExpectTree -and -not (Same-Commit $treeCommit $ExpectTree)) {
        $reason = "commit mismatch: test tree is '$treeCommit', expected '$ExpectTree'"; $exitCode = 12; throw $reason
    }

    if ($Tools) {
        if (-not (Test-Path $Tools)) { throw "tools zip not found: $Tools" }
        $inplaceBin = Join-Path $root 'inplace\bin'
        New-Item -ItemType Directory -Force $inplaceBin | Out-Null
        & $tarExe -xf $Tools -C $inplaceBin
        if ($LASTEXITCODE -ne 0) { throw "tar failed on $Tools : $LASTEXITCODE" }
        State "tools: $Tools -> $inplaceBin : $((Get-ChildItem $inplaceBin -File).Name -join ' ')" | Out-Null
    }

    # testlib.py's report_stats() records nothing unless `git rev-parse HEAD` works.
    if (-not (Test-Path (Join-Path $root '.git'))) {
        $git = Get-Command git -ErrorAction Stop
        & $git.Source -C $root init -q
        & $git.Source -C $root -c user.name=testsuite -c user.email=testsuite@localhost commit -q --allow-empty -m "testsuite tree $treeCommit"
        if ($LASTEXITCODE -ne 0) { throw "git commit in $root failed: $LASTEXITCODE" }
        State "git: empty repository with one commit in $root (perf metrics need git rev-parse HEAD)" | Out-Null
    }

    # GHC leaks ghc*_tmp_* dirs; a per-run temp dir keeps them out of $Msys2\tmp.
    $runTmp = Join-Path $Work ('tmp-' + (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ'))
    New-Item -ItemType Directory -Force $runTmp | Out-Null
    $env:TMP = $runTmp; $env:TEMP = $runTmp; $env:TMPDIR = $runTmp
    $msysTmpBefore = MsysGhcTmpCount
    State "temp dir $runTmp; $Msys2\tmp has $msysTmpBefore ghc*_tmp_* dirs before the run" | Out-Null

    # inherit: the login shell keeps the Windows PATH, for git.
    $env:MSYSTEM = 'MSYS'; $env:CHERE_INVOKING = '1'; $env:MSYS2_PATH_TYPE = 'inherit'

    # Tests run a bare python3 or python. A dir of their own exposes nothing else from $Python's dir, and a copy of a uv
    # shim runs the same interpreter.
    $shim = Join-Path $Work 'pyshim'
    New-Item -ItemType Directory -Force $shim | Out-Null
    $pyHash = (Get-FileHash $Python).Hash
    foreach ($n in 'python3.exe', 'python.exe') {
        $d = Join-Path $shim $n
        if (-not (Test-Path $d) -or (Get-FileHash $d).Hash -ne $pyHash) { Copy-Item -Force $Python $d }
    }
    $env:PATH = "$shim;$env:PATH"
    State "env: PATH of the make child, Windows form ($($env:PATH.Length) chars; pyshim first) = $env:PATH" | Out-Null
    # Also through `sh -c`, as the driver runs pre_cmd.
    $chk = Join-Path $logs 'shell-check.sh'
    $chkText = @'
printf 'PATH=%s\n' "$PATH"
printf 'python3=%s\n' "$(command -v python3)"
printf 'python=%s\n' "$(command -v python)"
printf 'sh-python3=%s\n' "$(sh -c 'command -v python3')"
printf 'python3-version=%s\n' "$(python3 -c 'import sys; print(sys.version.split()[0], sys.executable)')"
'@
    [IO.File]::WriteAllText($chk, ($chkText -replace "`r`n", "`n") + "`n")
    $chkOut = @(& $bash -l (MsysPath $chk) 2>&1 | ForEach-Object { "$_" })
    $chkRc = $LASTEXITCODE
    $chkMap = @{}
    foreach ($l in $chkOut) { if ($l -match '^(PATH|python3|python|sh-python3|python3-version)=(.*)$') { $chkMap[$Matches[1]] = $Matches[2] } }
    State "env: PATH of the test shell, msys form (bash -l, same environment; $($chkMap['PATH'].Length) chars) = $($chkMap['PATH'])" | Out-Null
    State "env: test shell resolves python3=$($chkMap['python3']) python=$($chkMap['python']) sh -c python3=$($chkMap['sh-python3']); python3 runs: $($chkMap['python3-version']) (shell exit $chkRc)" | Out-Null
    $shimMsys = (MsysPath $shim).ToLower()
    foreach ($k in 'python3', 'python', 'sh-python3') {
        if (-not $chkMap[$k] -or -not $chkMap[$k].ToLower().StartsWith($shimMsys + '/')) {
            $reason = "test shell does not resolve $k to the pyshim dir ($shimMsys): '$($chkMap[$k])'"; $exitCode = 13; throw $reason
        }
    }
    if ($chkRc -ne 0 -or -not $chkMap['python3-version']) { $reason = "python3 does not run in the test shell (exit $chkRc): $($chkOut -join ' | ')"; $exitCode = 13; throw $reason }
    $only = if ($Only) { "TEST='$Only'" } else { '' }
    $mt = MsysPath $runTmp

    # Outside a git checkout the driver runs perf tests only with a METRICS_FILE, and it appends to it.
    $metrics = Join-Path $logs 'perf-metrics.tsv'
    if ((Test-Path $metrics) -and -not (Select-String -Path $metrics -Pattern '\S' -Quiet)) {
        Remove-Item $metrics
        State "metrics: an earlier perf-metrics.tsv had no rows and was removed; this run starts a fresh $metrics" | Out-Null
    } elseif (Test-Path $metrics) {
        $old = Get-Item $metrics
        $oldRows = @(Get-Content $metrics | Where-Object { $_.Trim() }).Count
        $aside = Join-Path $logs ('perf-metrics-' + $old.LastWriteTimeUtc.ToString('yyyyMMddTHHmmssZ') + '.tsv')
        for ($i = 1; Test-Path $aside; $i++) { $aside = Join-Path $logs ('perf-metrics-' + $old.LastWriteTimeUtc.ToString('yyyyMMddTHHmmssZ') + "-$i.tsv") }
        Move-Item $metrics $aside
        State "metrics: an earlier perf-metrics.tsv ($oldRows rows, $($old.Length) bytes, last written $($old.LastWriteTimeUtc.ToString('u'))) was moved to $aside; this run starts a fresh $metrics" | Out-Null
    } else {
        State "metrics: no earlier perf-metrics.tsv; this run starts a fresh $metrics" | Out-Null
    }
    # tests/linters/Makefile does not include boilerplate.mk, where the other tools get their defaults.
    $changelogD = Join-Path $root 'inplace\bin\changelog-d.exe'
    $toolVars = if ($Tools -and (Test-Path $changelogD)) { "CHANGELOG_D='$(MsysPath $changelogD)' " } else { '' }
    # /etc/profile resets TMP and TEMP to /tmp in a login shell. T18382 reads TEST_HC from the environment.
    # -v3 prints a start line for every test case; the driver's stdout is block-buffered when redirected.
    $runOpts = $extraOpts
    $verbose = ''
    if (-not $NoTimeline) {
        $runOpts += ' -e "sys.stdout.reconfigure(line_buffering=True)"'
        $verbose = 'VERBOSE=3 '
    }
    $cmd = "export TMP='$mt' TEMP='$mt' TMPDIR='$mt' TEST_HC='$(MsysPath $ghc)'; " +
           "make -C testsuite/tests test TEST_HC='$(MsysPath $ghc)' PYTHON='$(MsysPath $Python)' " +
           "THREADS=$Threads SPEED=$Speed SUMMARY_FILE='$(MsysPath (Join-Path $logs 'summary.txt'))' " +
           "JUNIT_FILE='$(MsysPath (Join-Path $logs 'junit.xml'))' " +
           "METRICS_FILE='$(MsysPath $metrics)' " +
           "EXTRA_RUNTEST_OPTS='$runOpts' $verbose$toolVars$only" + $(if ($Make) { " $Make" } else { '' })
    State "env: TEST_HC=$(MsysPath $ghc) exported to the make child (msys form, as passed to make)" | Out-Null
    State "running: $cmd" | Out-Null
    # A script, so the -e option's double quotes need no extra quoting layer.
    $runMake = Join-Path $logs 'run-make.sh'
    [IO.File]::WriteAllText($runMake, $cmd + "`n")

    if ($ProcessMemoryMB -ne 0 -and $ProcessMemoryMB -lt 512) { throw "-ProcessMemoryMB must be 0 (no cap) or at least 512, got $ProcessMemoryMB" }
    $log = Join-Path $logs 'testsuite.log'
    $timeline = Join-Path $logs 'timeline.tsv'
    $cmdline = "`"$cmdExe`" /s /c `"`"$bash`" -l `"$(MsysPath $runMake)`" > `"$log`" 2>&1`""
    $job = New-Object RunnerJob -ArgumentList $ProcessMemoryMB, $log, $(if ($NoTimeline) { $null } else { $timeline })
    State "job: make child in a job object with a per-process commit limit of $(if ($ProcessMemoryMB) { "$ProcessMemoryMB MB (JOB_OBJECT_LIMIT_PROCESS_MEMORY)" } else { 'none (accounting only)' }); timeline: $(if ($NoTimeline) { 'off' } else { "$timeline (VERBOSE=3, polled every 250 ms)" })" | Out-Null
    $procId = $job.Start($cmdline, $root)
    $tests = Join-Path $root 'testsuite\tests'
    $every = [TimeSpan]::FromMinutes($LogEveryMinutes)
    $next = Get-Date
    while (-not $job.WaitForExit(15000)) {
        foreach ($e in $job.DrainEvents()) { State "memory-cap: $e" | Out-Null }
        if (-not $NoIservSweep) { IservSweep $runTmp }
        $free = FreeGB
        if ($free -lt $AbortFreeGB) {
            $aborted = $true
            $reason = "aborted: $free GB free on $($drive.Name), below $AbortFreeGB GB (latest test: $(LatestTest $tests))"
            $exitCode = 11
            State "free-space: $free GB; $reason; killing process tree $procId" | Out-Null
            KillTree $procId
            $job.Kill()
            break
        }
        if ((Get-Date) -ge $next) {
            State "free-space: $free GB on $($drive.Name); latest test: $(LatestTest $tests); peak commit of any process so far: $([math]::Round($job.PeakProcessBytes / 1MB)) MB" | Out-Null
            $next = (Get-Date) + $every
        }
    }
    foreach ($e in $job.DrainEvents()) { State "memory-cap: $e" | Out-Null }
    if (-not $aborted) {
        $code = $job.ExitCode
        $reason = "make exit $code"
        $exitCode = $code
    }
    State "job: peak commit of any single process in the run: $([math]::Round($job.PeakProcessBytes / 1MB)) MB (limit $(if ($ProcessMemoryMB) { "$ProcessMemoryMB MB" } else { 'none' }))" | Out-Null
    State "free-space: $(FreeGB) GB on $($drive.Name) after the run; $Msys2\tmp has $(MsysGhcTmpCount) ghc*_tmp_* dirs (before: $msysTmpBefore)" | Out-Null
} catch {
    if (-not $reason) { $reason = "error: $($_.Exception.Message)"; $exitCode = 13 }
} finally {
    try {
        if ($aborted) { SweepStragglers }
        if ($job) {
            foreach ($e in $job.DrainEvents()) { State "memory-cap: $e" | Out-Null }
            $job.Dispose()
            if (-not $NoTimeline) { State "timeline: $($job.TimelineLines) marker lines in $(Join-Path $logs 'timeline.tsv')" | Out-Null }
        }
        State "iserv-sweep: run total $($script:sweepFiles) .iserv file(s), $([math]::Round($script:sweepBytes / 1MB, 1)) MiB removed during the run, $($script:sweepDirs) empty ghc*_tmp_* dir(s) removed (sweep $(if ($NoIservSweep) { 'off: -NoIservSweep' } else { 'on' }))" | Out-Null
        if ($runTmp -and (Test-Path $runTmp)) {
            $leaked = @(Get-ChildItem $runTmp -Force -ErrorAction SilentlyContinue).Count
            # A program still running from the temp dir keeps it locked.
            for ($i = 1; $i -le 6; $i++) {
                & $cmdExe /c rd /s /q $runTmp 2>$null
                if (-not (Test-Path $runTmp)) { break }
                Get-CimInstance Win32_Process | Where-Object { $_.ExecutablePath -like "$runTmp\*" } | ForEach-Object {
                    State "stopping $($_.ProcessId) $($_.ExecutablePath), still running from the temp dir" | Out-Null
                    Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
                }
                Start-Sleep 5
            }
            $gone = if (Test-Path $runTmp) { 'FAILED to remove: ' + ((Get-ChildItem $runTmp -Force -ErrorAction SilentlyContinue).Name -join ' ') } else { "removed (attempt $i)" }
            State "temp dir $runTmp ($leaked entries at the end): $gone" | Out-Null
        }
    } catch { State "cleanup error: $($_.Exception.Message)" | Out-Null }
    State "free-space: $(FreeGB) GB at the end" | Out-Null
    State "finished: $reason" | Out-Null
}
exit $exitCode
