# Internal lifecycle helpers for packaged Windows start/stop/update.
function Resolve-SearxngRoot([string]$Root) {
    $Full = [IO.Path]::GetFullPath($Root)
    if ($Full -ieq [IO.Path]::GetPathRoot($Full)) { return $Full }
    $Full.TrimEnd('\','/')
}

function Invoke-SearxngLifecycle {
    param([Parameter(Mandatory)][string]$Root, [Parameter(Mandatory)][scriptblock]$Action)
    $Key = (Resolve-SearxngRoot $Root).ToUpperInvariant()
    $Digest = [Security.Cryptography.SHA256]::Create()
    try { $Name = [BitConverter]::ToString($Digest.ComputeHash([Text.Encoding]::UTF8.GetBytes($Key))).Replace('-','') }
    finally { $Digest.Dispose() }
    $Mutex = [Threading.Mutex]::new($false, "Global\SearxngWindows-$Name")
    $Acquired = $false
    try {
        try { $Acquired = $Mutex.WaitOne(5000) }
        catch [Threading.AbandonedMutexException] { $Acquired = $true }
        if (!$Acquired) { throw 'Another SearXNG lifecycle operation is running for this installation.' }
        & $Action
    } finally {
        if ($Acquired) { $Mutex.ReleaseMutex() }
        $Mutex.Dispose()
    }
}

function Get-Argv($Process) {
    if (!$Process -or !$Process.ExecutablePath -or !$Process.CommandLine -or !$Process.CreationDate) { return }
    foreach ($Match in [regex]::Matches($Process.CommandLine, '"([^"]*)"|([^\s"]+)')) {
        if ($Match.Groups[1].Success) { $Match.Groups[1].Value } else { $Match.Groups[2].Value }
    }
}

function Get-Runner($Process) {
    if ($Process.Name -notin @('powershell.exe','pwsh.exe') -or [IO.Path]::GetFileName([string]$Process.ExecutablePath) -ine $Process.Name) { return }
    $ArgsList = @(Get-Argv $Process)
    # Do not interpret a shell -Command or -EncodedCommand payload as file execution.
    for ($Index = 1; $Index + 1 -lt $ArgsList.Count; $Index++) {
        switch ($ArgsList[$Index]) {
            { $_ -in @('-NoProfile','-NoLogo','-NonInteractive') } { continue }
            '-ExecutionPolicy' { $Index++; continue }
            '-File' {
                if ($ArgsList[$Index + 1] -notin @($WebRunner,$BrokerRunner)) { return }
                # The managed launchers always supply their explicit normalized root.
                $HasRoot = $false
                $HasBrokerMode = $false
                for ($J = $Index + 2; $J -lt $ArgsList.Count; $J += 2) {
                    if ($J + 1 -ge $ArgsList.Count) { return }
                    switch ($ArgsList[$J]) {
                        '-Root' {
                            if ($HasRoot -or $ArgsList[$J + 1].TrimEnd('\') -ine $RootFull) { return }
                            $HasRoot = $true
                        }
                        '-BrokerMode' {
                            if ($HasBrokerMode -or $ArgsList[$Index + 1] -ine $WebRunner -or $ArgsList[$J + 1] -cne 'Disabled') { return }
                            $HasBrokerMode = $true
                        }
                        { $_ -in @('-ProxyUrl','-EnvFile') } {}
                        default { return }
                    }
                }
                if ($HasRoot) { return $ArgsList[$Index + 1] }
                return
            }
            default { return }
        }
    }
}

function Test-Venv($Process) {
    $Process -and $Process.ExecutablePath -in @((Join-Path $Venv 'python.exe'),(Join-Path $Venv 'pythonw.exe'))
}

function Get-Parent($Process, $Map) {
    $Parent = $Map[[int]$Process.ParentProcessId]
    if ($Parent -and $Parent.CreationDate -and $Parent.CreationDate -le $Process.CreationDate) { $Parent }
}

function Get-ServiceKind($Process, $Map) {
    if ($Process.Name -notin @('python.exe','pythonw.exe') -or [IO.Path]::GetFileName([string]$Process.ExecutablePath) -ine $Process.Name) { return }
    $Argv = @(Get-Argv $Process)
    if ($Argv.Count -ne 2) { return }
    $Parent = Get-Parent $Process $Map
    $Launcher = $Process
    if (!(Test-Venv $Process)) {
        if (!(Test-Venv $Parent)) { return }
        $LauncherArgv = @(Get-Argv $Parent)
        if ($LauncherArgv.Count -ne 2 -or $LauncherArgv[1] -ine $Argv[1]) { return }
        $Launcher = $Parent
    }

    if ($Argv[1] -ieq $Broker) { return 'Broker' }
    if ($Argv[1] -ieq $Web) { return 'Web' }
    if ($Argv[1] -in @('searx\webapp.py','searx/webapp.py')) {
        $Origin = Get-Parent $Launcher $Map
        if ((Get-Runner $Origin) -ieq $WebRunner) { return 'Web' }
    }
}


function Get-SearxngProcessInventory {
    param([Parameter(Mandatory)][string]$Root)
    $RootFull = Resolve-SearxngRoot $Root
    $Venv = Join-Path $RootFull ".venv\Scripts"
    $Broker = Join-Path $RootFull "api_pool\app.py"
    $Web = Join-Path $RootFull "searxng\searx\webapp.py"
    $WebRunner = Join-Path $RootFull "scripts\run.ps1"
    $BrokerRunner = Join-Path $RootFull "scripts\run_broker.ps1"
    $ProcessNames = "Name='python.exe' OR Name='pythonw.exe' OR Name='powershell.exe' OR Name='pwsh.exe'"
    $Processes = @(Get-CimInstance Win32_Process -Filter $ProcessNames -ErrorAction Stop)
    $Map = @{}
    $Targets = @{}
    foreach ($Process in $Processes) { $Map[[int]$Process.ProcessId] = $Process }
    foreach ($Process in $Processes) {
        $Kind = Get-ServiceKind $Process $Map
        if ($Kind) {
            $Targets[[int]$Process.ProcessId] = @{ Process = $Process; Role = $Kind; IsRunner = $false; IsVenv = [bool](Test-Venv $Process) }
            continue
        }
        $Runner = Get-Runner $Process
        if ($Runner) {
            $Kind = if ($Runner -ieq $WebRunner) { 'Web' } else { 'Broker' }
            $Targets[[int]$Process.ProcessId] = @{ Process = $Process; Role = $Kind; IsRunner = $true; IsVenv = $false }
        }
    }
    $Identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        foreach ($Item in $Targets.Values) {
            $Process = $Item.Process
            try {
                $Owner = Invoke-CimMethod -InputObject $Process -MethodName GetOwnerSid -ErrorAction Stop
            } catch {
                # A disappearing target is normal. A live but unreadable matching
                # target cannot be classified safely and blocks the operation.
                if (!(Get-CimInstance Win32_Process -Filter "ProcessId = $($Process.ProcessId)" -ErrorAction Stop)) { continue }
                throw
            }
            if ($Owner.ReturnValue -ne 0 -or !$Owner.Sid) {
                if (!(Get-CimInstance Win32_Process -Filter "ProcessId = $($Process.ProcessId)" -ErrorAction Stop)) { continue }
                throw 'Could not verify the Windows owner of a matching SearXNG process.'
            }
            if ($Owner.Sid -cne $Identity.User.Value) { continue }
            [pscustomobject]@{
                Role = $Item.Role
                ProcessId = [int]$Process.ProcessId
                CreationDate = $Process.CreationDate
                Name = $Process.Name
                ExecutablePath = $Process.ExecutablePath
                CommandLine = $Process.CommandLine
                ParentProcessId = $Process.ParentProcessId
                IsRunner = $Item.IsRunner
                IsVenv = $Item.IsVenv
            }
        }
    } finally { $Identity.Dispose() }
}

function Get-SearxngPortState {
    param([Parameter(Mandatory)][string]$Root, [ValidateSet('Web','Broker')][string]$Role,
          [ValidateRange(1,65535)][int]$Port, [object[]]$Inventory)
    if (!$PSBoundParameters.ContainsKey('Inventory')) {
        $Inventory = @(Get-SearxngProcessInventory -Root $Root)
    }
    $Listeners = @(Get-CimInstance -Namespace 'root/StandardCimv2' -ClassName MSFT_NetTCPConnection -Filter "LocalPort = $Port AND State = 2" -ErrorAction Stop)
    $ListenerPids = @($Listeners | ForEach-Object { [int]$_.OwningProcess } | Sort-Object -Unique)
    $State = 'Vacant'
    if ($ListenerPids.Count) {
        $State = 'Owned'
        foreach ($Id in $ListenerPids) {
            $Match = @($Inventory | Where-Object { $_.Role -eq $Role -and !$_.IsRunner -and $_.ProcessId -eq $Id })
            if ($Match.Count -ne 1) { $State = 'Foreign'; break }
            $Current = Get-CimInstance Win32_Process -Filter "ProcessId = $Id" -ErrorAction Stop
            if (!(Test-SearxngProcessIdentity $Current $Match[0])) { $State = 'Foreign'; break }
        }
    }
    [pscustomobject]@{ State = $State; ListenerPids = [int[]]$ListenerPids; Role = $Role; Port = $Port }
}

function Stop-SearxngPinnedProcess($Current) {
    if (!('SearxLocalStop.ProcessHandle' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Security.Principal;

namespace SearxLocalStop {
    public static class ProcessHandle {
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool GetProcessTimes(IntPtr handle, out long created, out long exited, out long kernel, out long user);
        [DllImport("advapi32.dll", SetLastError=true)]
        static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool TerminateProcess(IntPtr handle, uint code);
        [DllImport("kernel32.dll", SetLastError=true)]
        static extern bool CloseHandle(IntPtr handle);
        public static bool Stop(uint pid, long expected, string expectedSid) {
            IntPtr process = OpenProcess(0x1001, false, pid); // QUERY_LIMITED_INFORMATION | TERMINATE
            if (process == IntPtr.Zero) throw new Win32Exception(Marshal.GetLastWin32Error());
            try {
                long created, exited, kernel, user;
                if (!GetProcessTimes(process, out created, out exited, out kernel, out user))
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                // CIM has microsecond precision, so ignore only the sub-microsecond FILETIME digit.
                if (created / 10 != expected / 10) return false;
                IntPtr token;
                if (!OpenProcessToken(process, 0x0008, out token)) // TOKEN_QUERY
                    throw new Win32Exception(Marshal.GetLastWin32Error());
                try {
                    using (var identity = new WindowsIdentity(token)) {
                        if (identity.User == null || identity.User.Value != expectedSid) return false;
                    }
                } finally { CloseHandle(token); }
                if (!TerminateProcess(process, 1)) throw new Win32Exception(Marshal.GetLastWin32Error());
                return true;
            } finally { CloseHandle(process); }
        }
    }
}
'@
    }
    $Date = [datetime]$Current.CreationDate
    $SameUser = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    try {
        [SearxLocalStop.ProcessHandle]::Stop([uint32]$Current.ProcessId, $Date.ToFileTimeUtc(), $SameUser.User.Value)
    } finally { $SameUser.Dispose() }
}

function Test-SearxngProcessIdentity($Current, $Target) {
    [bool]($Current -and $Current.CreationDate -eq $Target.CreationDate -and
        $Current.ExecutablePath -ieq $Target.ExecutablePath -and $Current.CommandLine -ceq $Target.CommandLine -and
        $Current.ParentProcessId -eq $Target.ParentProcessId)
}

function Wait-SearxngTargetRetired($Target) {
    # An interpreter redirector or runner may be exiting naturally after its
    # child stops. CIM can still show the PID with incomplete identity fields.
    # Only an absent PID or a demonstrably new creation time proves retirement.
    $Timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $Current = Get-CimInstance Win32_Process -Filter "ProcessId = $([int]$Target.ProcessId)" -ErrorAction Stop
        if (!$Current) { return $true }
        if ($Current.CreationDate -and $Target.CreationDate -and
            $Current.CreationDate -ne $Target.CreationDate) { return $true }
        if ($Timer.ElapsedMilliseconds -ge 1000) { return $false }
        Start-Sleep -Milliseconds 50
    } while ($true)
}

function Stop-SearxngOwnedProcess {
    param([Parameter(Mandatory)]$Target)
    $Id = [int]$Target.ProcessId
    if ($Id -eq $PID -or $Id -lt 1) { return $false }
    $Current = Get-CimInstance Win32_Process -Filter "ProcessId = $Id" -ErrorAction Stop
    if (!$Current) { return $true }
    if (!(Test-SearxngProcessIdentity $Current $Target)) {
        return (Wait-SearxngTargetRetired $Target)
    }
    try { $Stopped = Stop-SearxngPinnedProcess $Current }
    catch {
        if (Wait-SearxngTargetRetired $Target) { return $true }
        throw
    }
    if ($Stopped) { return $true }
    return (Wait-SearxngTargetRetired $Target)
}
