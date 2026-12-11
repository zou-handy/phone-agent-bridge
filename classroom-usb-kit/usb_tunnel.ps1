param(
    [Parameter(Mandatory = $true)]
    [ValidateSet("webui", "clear")]
    [string]$Mode,
    [string]$Serial = "",
    [int]$Port = 0,
    [string]$StartUrl = "",
    [switch]$NoBrowser,
    [switch]$NoWatch,
    [switch]$ProbeOnly
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$preferredSerial = if ($Serial) { $Serial.Trim() } elseif ($env:PC_BRIDGE_SERIAL) { $env:PC_BRIDGE_SERIAL.Trim() } else { "" }

$adbExe = Join-Path $scriptDir "adb.exe"
if (-not (Test-Path -LiteralPath $adbExe)) {
    $adbInPath = Get-Command "adb.exe" -ErrorAction SilentlyContinue
    if ($adbInPath) {
        $adbExe = $adbInPath.Source
    }
}

function Invoke-AdbCommand {
    param(
        [Parameter(Mandatory = $true)][string]$AdbPath,
        [Parameter(Mandatory = $true)][string[]]$Arguments,
        [int]$TimeoutMs = 15000
    )

    $quotedArgs = ($Arguments | ForEach-Object {
        if ($_ -eq "" -or $_ -match '[\s"]') {
            '"' + ($_ -replace '"', '\"') + '"'
        } else {
            $_
        }
    }) -join ' '

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $AdbPath
    $psi.Arguments = $quotedArgs
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = -1
                Stdout   = ""
                Stderr   = ("adb timed out after " + $TimeoutMs + "ms: " + $quotedArgs)
            }
        }
        $stdout = if ($stdoutTask.Wait(2000)) { $stdoutTask.Result } else { "" }
        $stderr = if ($stderrTask.Wait(2000)) { $stderrTask.Result } else { "" }
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            Stdout   = if ($null -ne $stdout) { $stdout } else { "" }
            Stderr   = if ($null -ne $stderr) { $stderr } else { "" }
        }
    } finally {
        $proc.Dispose()
    }
}

function Resolve-AdbTarget {
    param(
        [Parameter(Mandatory = $true)][string]$AdbPath,
        [string]$PreferredSerial = ""
    )

    $res = Invoke-AdbCommand -AdbPath $AdbPath -Arguments @("devices", "-l") -TimeoutMs 10000
    if ($res.ExitCode -ne 0) {
        $err = ($res.Stderr + "`n" + $res.Stdout).Trim()
        return [PSCustomObject]@{
            Ok           = $false
            Serial       = $null
            TargetArgs   = @()
            Transport    = $null
            TargetLabel  = ""
            OnlineCount  = 0
            Devices      = @()
            Online       = @()
            Unauthorized = @()
            Offline      = @()
            Note         = ""
            Error        = ("adb devices -l failed (exit=" + $res.ExitCode + "): " + $err)
        }
    }

    $allDevices = New-Object System.Collections.ArrayList
    $lines = $res.Stdout -split '\r\n|\r|\n'
    foreach ($rawLine in $lines) {
        $line = $rawLine.Trim()
        if (-not $line) { continue }
        if ($line -like "List of devices attached*") { continue }
        if ($line.StartsWith("*")) { continue }

        if ($line -match '^(\(no serial number\)|\S+)\s+(device|offline|unauthorized|authorizing|recovery|sideload|bootloader|host|no permissions)\b(.*)$') {
            $devSerial = $Matches[1]
            $devState  = $Matches[2]
            $devMeta   = $Matches[3].Trim()

            $isWireless = ($devSerial -match ':\d+$') -or ($devSerial -match '\._adb(-tls-connect)?\._tcp\.?$')
            $isEmulator = ($devSerial -match '^emulator-\d+$')
            $hasUsbMeta = ($devMeta -match '(^|\s)usb:')
            $transport  = if ($hasUsbMeta -and -not $isWireless -and -not $isEmulator) {
                "usb"
            } elseif ($isWireless) {
                "wireless"
            } elseif ($isEmulator) {
                "emulator"
            } else {
                "usb"
            }

            [void]$allDevices.Add([PSCustomObject]@{
                Serial    = $devSerial
                State     = $devState
                Transport = $transport
                Meta      = $devMeta
            })
        }
    }

    $devicesArr   = @($allDevices.ToArray())
    $online       = @($devicesArr | Where-Object { $_.State -eq "device" })
    $unauthorized = @($devicesArr | Where-Object { $_.State -eq "unauthorized" })
    $offline      = @($devicesArr | Where-Object { $_.State -eq "offline" })

    if ($online.Count -eq 0) {
        $reason = "No online ADB device found. Connect phone via USB and enable USB Debugging."
        if ($unauthorized.Count -gt 0) {
            $uList = ($unauthorized | ForEach-Object { $_.Serial }) -join ", "
            $reason = "ADB device unauthorized (" + $uList + "). Tap 'Allow USB Debugging' on phone."
        } elseif ($offline.Count -gt 0) {
            $oList = ($offline | ForEach-Object { $_.Serial }) -join ", "
            $reason = "ADB device offline (" + $oList + "). Replug USB cable."
        }
        return [PSCustomObject]@{
            Ok           = $false
            Serial       = $null
            TargetArgs   = @()
            Transport    = $null
            TargetLabel  = ""
            OnlineCount  = 0
            Devices      = $devicesArr
            Online       = @()
            Unauthorized = $unauthorized
            Offline      = $offline
            Note         = ""
            Error        = $reason
        }
    }

    $chosen = $null
    $note   = ""

    if ($PreferredSerial) {
        $match = @($online | Where-Object { $_.Serial -eq $PreferredSerial })
        if ($match.Count -ge 1) {
            $chosen = $match[0]
            $note   = "Using pinned serial: " + $chosen.Serial
        } else {
            $onlineList = ($online | ForEach-Object { $_.Serial + "(" + $_.Transport + ")" }) -join ", "
            return [PSCustomObject]@{
                Ok           = $false
                Serial       = $null
                TargetArgs   = @()
                Transport    = $null
                TargetLabel  = ""
                OnlineCount  = $online.Count
                Devices      = $devicesArr
                Online       = $online
                Unauthorized = $unauthorized
                Offline      = $offline
                Note         = ""
                Error        = ("Pinned serial '" + $PreferredSerial + "' is not online. Online devices: " + $onlineList)
            }
        }
    }

    if (-not $chosen) {
        $usbOnline  = @($online | Where-Object { $_.Transport -eq "usb" })
        $wifiOnline = @($online | Where-Object { $_.Transport -eq "wireless" })
        $emuOnline  = @($online | Where-Object { $_.Transport -eq "emulator" })

        if ($usbOnline.Count -eq 1) {
            $chosen = $usbOnline[0]
            if ($online.Count -gt 1) {
                $others = ($online | Where-Object { $_.Serial -ne $chosen.Serial } | ForEach-Object { $_.Serial + "(" + $_.Transport + ")" }) -join ", "
                $note = "Multiple ADB devices online (" + $online.Count + "); preferring physical USB serial " + $chosen.Serial + " (ignoring: " + $others + ")"
            }
        } elseif ($usbOnline.Count -gt 1) {
            $chosen = $usbOnline[0]
            $usbList = ($usbOnline | ForEach-Object { $_.Serial }) -join ", "
            $note = "Multiple physical USB devices online (" + $usbList + "); selecting first USB serial " + $chosen.Serial
        } elseif ($wifiOnline.Count -eq 1) {
            $chosen = $wifiOnline[0]
            $note = "No physical USB device online; falling back to sole wireless ADB device: " + $chosen.Serial
        } elseif ($wifiOnline.Count -gt 1) {
            $wList = ($wifiOnline | ForEach-Object { $_.Serial }) -join ", "
            return [PSCustomObject]@{
                Ok           = $false
                Serial       = $null
                TargetArgs   = @()
                Transport    = $null
                TargetLabel  = ""
                OnlineCount  = $online.Count
                Devices      = $devicesArr
                Online       = $online
                Unauthorized = $unauthorized
                Offline      = $offline
                Note         = ""
                Error        = ("Multiple wireless ADB devices online (" + $wList + ") and no physical USB device found. Plug in USB or pass -Serial.")
            }
        } elseif ($emuOnline.Count -ge 1) {
            $chosen = $emuOnline[0]
            $note = "No physical USB/wireless device online; selecting emulator: " + $chosen.Serial
        }
    }

    $targetArgs = if ($chosen.Serial -and $chosen.Serial -ne "(no serial number)") {
        @("-s", $chosen.Serial)
    } elseif ($chosen.Transport -eq "usb") {
        @("-d")
    } else {
        @("-s", $chosen.Serial)
    }

    $targetLabel = $chosen.Transport + " " + ($targetArgs -join " ")
    return [PSCustomObject]@{
        Ok           = $true
        Serial       = $chosen.Serial
        TargetArgs   = $targetArgs
        Transport    = $chosen.Transport
        TargetLabel  = $targetLabel
        OnlineCount  = $online.Count
        Devices      = $devicesArr
        Online       = $online
        Unauthorized = $unauthorized
        Offline      = $offline
        Note         = $note
        Error        = ""
    }
}

function Get-NonAdbPortOwner {
    param(
        [Parameter(Mandatory = $true)][int]$PortNumber
    )

    try {
        $conns = @(Get-NetTCPConnection -LocalPort $PortNumber -State Listen -ErrorAction SilentlyContinue)
        foreach ($conn in $conns) {
            $localAddr = [string]$conn.LocalAddress
            if ($localAddr -and ($localAddr -ne "127.0.0.1") -and ($localAddr -ne "0.0.0.0") -and ($localAddr -ne "::") -and ($localAddr -ne "::1")) {
                continue
            }
            $procId = $conn.OwningProcess
            if ($null -eq $procId -or $procId -le 0) { continue }
            $procName = "pid:" + $procId
            try {
                $proc = Get-Process -Id $procId -ErrorAction SilentlyContinue
                if ($proc -and $proc.ProcessName) {
                    $procName = $proc.ProcessName
                }
            } catch {}
            if ($procName -ieq "adb") {
                continue
            }
            return [PSCustomObject]@{
                Busy        = $true
                ProcessName = $procName
                ProcessId   = $procId
            }
        }
    } catch {}

    return [PSCustomObject]@{
        Busy        = $false
        ProcessName = ""
        ProcessId   = 0
    }
}

function Ensure-AdbForward {
    param(
        [Parameter(Mandatory = $true)][string]$AdbPath,
        [Parameter(Mandatory = $true)]$Target,
        [Parameter(Mandatory = $true)][int]$PortNumber,
        [switch]$ForceRebind
    )

    $busyInfo = Get-NonAdbPortOwner -PortNumber $PortNumber
    if ($busyInfo.Busy) {
        return [PSCustomObject]@{
            Ok      = $false
            Skipped = $true
            Reused  = $false
            Owner   = $busyInfo.ProcessName
            Error   = ""
        }
    }

    $tArgs = @($Target.TargetArgs)
    $spec = "tcp:" + $PortNumber
    $pattern = if ($Target.Serial -and $Target.Serial -ne "(no serial number)") {
        '(?m)^' + [regex]::Escape($Target.Serial) + '\s+' + [regex]::Escape($spec) + '\s+' + [regex]::Escape($spec) + '(\s|$)'
    } else {
        '(^|\s)' + [regex]::Escape($spec) + '\s+' + [regex]::Escape($spec) + '(\s|$)'
    }

    if (-not $ForceRebind) {
        $listRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("forward", "--list")) -TimeoutMs 10000
        if ($listRes.ExitCode -eq 0 -and ($listRes.Stdout -match $pattern)) {
            return [PSCustomObject]@{
                Ok      = $true
                Skipped = $false
                Reused  = $true
                Owner   = ""
                Error   = ""
            }
        }
    }

    $fwdRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("forward", $spec, $spec)) -TimeoutMs 10000
    $combined = ($fwdRes.Stderr + "`n" + $fwdRes.Stdout).Trim()
    if ($fwdRes.ExitCode -eq 0 -and ($combined -notmatch '(?i)\berror:')) {
        $verifyRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("forward", "--list")) -TimeoutMs 10000
        if ($verifyRes.ExitCode -eq 0 -and ($verifyRes.Stdout -match $pattern)) {
            return [PSCustomObject]@{
                Ok      = $true
                Skipped = $false
                Reused  = $false
                Owner   = ""
                Error   = ""
            }
        } elseif ($verifyRes.ExitCode -eq 0) {
            return [PSCustomObject]@{
                Ok      = $false
                Skipped = $false
                Reused  = $false
                Owner   = ""
                Error   = ("adb forward exited 0 but " + $spec + " was missing from forward --list")
            }
        } else {
            $vErr = ($verifyRes.Stderr + "`n" + $verifyRes.Stdout).Trim()
            return [PSCustomObject]@{
                Ok      = $false
                Skipped = $false
                Reused  = $false
                Owner   = ""
                Error   = ("adb forward --list verify failed (exit=" + $verifyRes.ExitCode + "): " + $vErr)
            }
        }
    }

    $errDetail = if ($combined) { "; " + $combined } else { "" }
    return [PSCustomObject]@{
        Ok      = $false
        Skipped = $false
        Reused  = $false
        Owner   = ""
        Error   = ("exit=" + $fwdRes.ExitCode + $errDetail)
    }
}

function Find-BrowserPath {
    $candidates = @()
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} "Microsoft\Edge\Application\msedge.exe") }
    if ($env:ProgramFiles)        { $candidates += (Join-Path $env:ProgramFiles "Microsoft\Edge\Application\msedge.exe") }
    if ($env:LocalAppData)        { $candidates += (Join-Path $env:LocalAppData "Microsoft\Edge\Application\msedge.exe") }
    if ($env:ProgramFiles)        { $candidates += (Join-Path $env:ProgramFiles "Google\Chrome\Application\chrome.exe") }
    if (${env:ProgramFiles(x86)}) { $candidates += (Join-Path ${env:ProgramFiles(x86)} "Google\Chrome\Application\chrome.exe") }
    if ($env:LocalAppData)        { $candidates += (Join-Path $env:LocalAppData "Google\Chrome\Application\chrome.exe") }

    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) {
            return $p
        }
    }

    foreach ($exeName in @("msedge.exe", "chrome.exe")) {
        $cmd = Get-Command $exeName -ErrorAction SilentlyContinue
        if ($cmd -and $cmd.Source) {
            return $cmd.Source
        }
    }

    return $null
}

function Launch-IsolatedWebUIBrowser {
    param(
        [Parameter(Mandatory = $true)][string]$Url,
        [Parameter(Mandatory = $true)][string]$ProfileDir
    )

    $browser = Find-BrowserPath
    if (-not $browser) {
        Write-Host "[FAIL] Neither Microsoft Edge nor Google Chrome was found on this PC." -ForegroundColor Red
        return $false
    }

    $argParts = New-Object System.Collections.ArrayList
    [void]$argParts.Add('--no-proxy-server')
    [void]$argParts.Add('--user-data-dir="' + $ProfileDir + '"')
    [void]$argParts.Add('--no-first-run')
    [void]$argParts.Add('--no-default-browser-check')
    [void]$argParts.Add('"' + $Url + '"')

    $argString = ($argParts.ToArray()) -join ' '
    Write-Host ("[OK] Launching isolated browser: " + $browser) -ForegroundColor Green
    Write-Host ("     URL:     " + $Url) -ForegroundColor Gray
    Write-Host ("     Profile: " + $ProfileDir) -ForegroundColor Gray
    Start-Process -FilePath $browser -ArgumentList $argString
    return $true
}

if (-not (Test-Path -LiteralPath $adbExe)) {
    Write-Host "[FAIL] adb.exe not found in current folder or system PATH." -ForegroundColor Red
    Write-Host "       Keep adb.exe, AdbWinApi.dll, AdbWinUsbApi.dll in this folder." -ForegroundColor Yellow
    exit 1
}

try {
    Start-Process -FilePath $adbExe -ArgumentList "start-server" -Wait -NoNewWindow -ErrorAction SilentlyContinue
} catch {}

if ($Mode -eq "clear") {
    Write-Host "==================================================================" -ForegroundColor Cyan
    Write-Host "  [3] Clear All Classroom USB ADB Tunnels (19999 / 8765)" -ForegroundColor Cyan
    Write-Host "==================================================================" -ForegroundColor Cyan

    $bridgePort = if ($env:PC_BRIDGE_PORT) { [int]$env:PC_BRIDGE_PORT } else { 19999 }
    $webuiPort  = if ($env:AGENT_WEBUI_PORT) { [int]$env:AGENT_WEBUI_PORT } else { 8765 }

    $stoppedProcs = 0
    try {
        $psProcs = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue)
        foreach ($p in $psProcs) {
            if ($p.ProcessId -eq $PID) { continue }
            $cmdLine = [string]$p.CommandLine
            if ($cmdLine -and ($cmdLine -match '(?i)(bridge_server\.ps1|usb_tunnel\.ps1)')) {
                try {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                    $stoppedProcs++
                    Write-Host ("[OK] Stopped running helper watchdog (PID " + $p.ProcessId + ")") -ForegroundColor Yellow
                } catch {}
            }
        }
    } catch {}
    if ($stoppedProcs -gt 0) {
        Start-Sleep -Milliseconds 300
    }

    $probe = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
    $onlineDevs = @($probe.Online)
    if ($onlineDevs.Count -eq 0) {
        Write-Host "[INFO] No online ADB device detected. Trying global forward cleanup..." -ForegroundColor DarkYellow
        [void](Invoke-AdbCommand -AdbPath $adbExe -Arguments @("forward", "--remove", ("tcp:" + $webuiPort)) -TimeoutMs 5000)
    } else {
        foreach ($dev in $onlineDevs) {
            $tArgs = if ($dev.Serial -and $dev.Serial -ne "(no serial number)") { @("-s", $dev.Serial) } else { @() }
            Write-Host ("[INFO] Cleaning device: " + $dev.Serial + " (" + $dev.Transport + ")") -ForegroundColor Cyan
            $r = Invoke-AdbCommand -AdbPath $adbExe -Arguments ($tArgs + @("forward", "--remove", ("tcp:" + $webuiPort))) -TimeoutMs 5000
            if ($r.ExitCode -eq 0) {
                Write-Host ("  [OK] Removed forward tcp:" + $webuiPort) -ForegroundColor Green
            } else {
                Write-Host ("  [--] forward tcp:" + $webuiPort + " was not active") -ForegroundColor DarkGray
            }
            $rv = Invoke-AdbCommand -AdbPath $adbExe -Arguments ($tArgs + @("reverse", "--remove", ("tcp:" + $bridgePort))) -TimeoutMs 5000
            if ($rv.ExitCode -eq 0) {
                Write-Host ("  [OK] Removed reverse tcp:" + $bridgePort) -ForegroundColor Green
            } else {
                Write-Host ("  [--] reverse tcp:" + $bridgePort + " was not active") -ForegroundColor DarkGray
            }
        }
    }

    $fwdAfter = Invoke-AdbCommand -AdbPath $adbExe -Arguments @("forward", "--list") -TimeoutMs 5000
    $fwdText = $fwdAfter.Stdout.Trim()
    Write-Host ""
    Write-Host ("Remaining adb forward rules: " + $(if ($fwdText) { "`n" + $fwdText } else { "(none)" })) -ForegroundColor Gray
    if ($onlineDevs.Count -gt 0) {
        foreach ($dev in $onlineDevs) {
            $tArgs = if ($dev.Serial -and $dev.Serial -ne "(no serial number)") { @("-s", $dev.Serial) } else { @() }
            $revAfter = Invoke-AdbCommand -AdbPath $adbExe -Arguments ($tArgs + @("reverse", "--list")) -TimeoutMs 5000
            $revText = $revAfter.Stdout.Trim()
            Write-Host ("Remaining adb reverse rules (" + $dev.Serial + "): " + $(if ($revText) { "`n" + $revText } else { "(none)" })) -ForegroundColor Gray
        }
    }
    Write-Host ""
    Write-Host "[OK] Cleanup complete. Windows network and system proxy were never modified." -ForegroundColor Green
    exit 0
}

$effectivePort = if ($Port -gt 0) { $Port } elseif ($env:AGENT_WEBUI_PORT) { [int]$env:AGENT_WEBUI_PORT } else { 8765 }
$effectiveUrl  = if ($StartUrl) { $StartUrl } else { "http://127.0.0.1:" + $effectivePort + "/" }
$profileDir    = Join-Path $env:TEMP "phone_agent_webui_browser"

if (-not $ProbeOnly) {
    Write-Host "==================================================================" -ForegroundColor Cyan
    Write-Host ("  [2/2] Phone Agent WebUI ONLY (forward tcp:" + $effectivePort + ")") -ForegroundColor Cyan
    Write-Host "  Decoupled: Does NOT start PC Agent Bridge (reverse 19999)." -ForegroundColor DarkCyan
    Write-Host "  Pure USB loopback (--no-proxy-server, zero login residue on PC)." -ForegroundColor DarkCyan
    Write-Host "==================================================================" -ForegroundColor Cyan
}

if ($ProbeOnly) {
    $probe = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
    Write-Host ("[Probe] Mode=" + $Mode + " Port=" + $effectivePort + " adb=" + $adbExe) -ForegroundColor Cyan
    if ($probe.Ok) {
        Write-Host ("[Probe] Selected target: " + $probe.TargetLabel) -ForegroundColor Green
        $busy = Get-NonAdbPortOwner -PortNumber $effectivePort
        if ($busy.Busy) {
            Write-Host ("[Probe] 127.0.0.1:" + $effectivePort + " is owned by " + $busy.ProcessName + " (PID " + $busy.ProcessId + ")") -ForegroundColor Yellow
        } else {
            Write-Host ("[Probe] 127.0.0.1:" + $effectivePort + " is available for adb forward") -ForegroundColor Gray
        }
        exit 0
    } else {
        Write-Host ("[Probe] [FAIL] " + $probe.Error) -ForegroundColor Red
        exit 1
    }
}

$mutexName = "Local\PhoneAgentUsbTunnel_webui_" + $effectivePort
$ownsMutex = $false
$mutex = $null
if (-not $NoWatch) {
    try {
        $mutex = New-Object System.Threading.Mutex($false, $mutexName)
        try {
            $ownsMutex = $mutex.WaitOne(0, $false)
        } catch [System.Threading.AbandonedMutexException] {
            $ownsMutex = $true
        }
    } catch {
        $ownsMutex = $true
    }
}

$managedByAdb = $false
$lastTargetArgs = @()

try {
    Write-Host "[1/2] Waiting for phone ADB debugging (USB preferred; tap Allow USB Debugging on phone if prompted)..." -ForegroundColor Yellow
    $target = $null
    $lastWaitMsg = ""
    while ($true) {
        $target = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
        if ($target.Ok) { break }
        if ($target.Error -ne $lastWaitMsg) {
            Write-Host ("[WAIT] " + $target.Error) -ForegroundColor DarkYellow
            $lastWaitMsg = $target.Error
        }
        Start-Sleep -Seconds 1
    }

    if ($target.Note) {
        Write-Host ("[INFO] " + $target.Note) -ForegroundColor DarkCyan
    }

    $lastTargetArgs = @($target.TargetArgs)
    $fwdRes = Ensure-AdbForward -AdbPath $adbExe -Target $target -PortNumber $effectivePort -ForceRebind:$ownsMutex
    if ($fwdRes.Ok) {
        $managedByAdb = $true
        Write-Host ("[OK] ADB forward active (" + $target.TargetLabel + "): PC 127.0.0.1:" + $effectivePort + " -> Phone 127.0.0.1:" + $effectivePort) -ForegroundColor Green
    } elseif ($fwdRes.Skipped) {
        Write-Host ("[WARN] PC 127.0.0.1:" + $effectivePort + " is already owned by " + $fwdRes.Owner + "; preserving existing local listener.") -ForegroundColor Yellow
    } else {
        Write-Host ("[FAIL] ADB forward failed (tcp:" + $effectivePort + "): " + $fwdRes.Error) -ForegroundColor Red
        exit 1
    }

    if (-not $NoBrowser) {
        $launched = Launch-IsolatedWebUIBrowser -Url $effectiveUrl -ProfileDir $profileDir
        if (-not $launched) {
            exit 1
        }
    }

    if ($NoWatch) {
        Write-Host ("[INFO] -NoWatch set: exiting while keeping tcp:" + $effectivePort + " active.") -ForegroundColor Gray
        $managedByAdb = $false
        exit 0
    }

    if (-not $ownsMutex) {
        Write-Host ("[INFO] Watchdog for tcp:" + $effectivePort + " is already running in another window. Browser launched.") -ForegroundColor DarkCyan
        $managedByAdb = $false
        exit 0
    }

    Write-Host ("[2/2] Watchdog READY for WebUI tcp:" + $effectivePort + " ONLY (2s USB hot-plug auto-heal).") -ForegroundColor Green
    Write-Host ("      Press Q (or Ctrl+C) to stop and cleanly remove ONLY forward tcp:" + $effectivePort + ".") -ForegroundColor Gray
    Write-Host "      Or run 3_...bat anytime to clear all ADB tunnels." -ForegroundColor DarkGray
    Write-Host "------------------------------------------------------------------"

    $lastSerial = $target.Serial
    $lastOk = $fwdRes.Ok
    $lastStatusKey = if ($fwdRes.Ok) { "ok:" + $target.Serial } elseif ($fwdRes.Skipped) { "skip:" + $fwdRes.Owner } else { "" }
    $lastCheckAt = Get-Date

    while ($true) {
        Start-Sleep -Milliseconds 250

        try {
            if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                $keyInfo = [Console]::ReadKey($true)
                if ($keyInfo.Key -eq [System.ConsoleKey]::Q) {
                    Write-Host ("[STOP] Q pressed. Stopping watchdog and removing forward tcp:" + $effectivePort + "...") -ForegroundColor Yellow
                    break
                }
            }
        } catch {}

        $now = Get-Date
        if (($now - $lastCheckAt).TotalMilliseconds -lt 2000) {
            continue
        }
        $lastCheckAt = $now

        try {
            $t = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
            if (-not $t.Ok) {
                $key = "wait:" + $t.Error
                if ($key -ne $lastStatusKey) {
                    Write-Host ("[Watchdog] [WAIT] " + $t.Error) -ForegroundColor DarkYellow
                    $lastStatusKey = $key
                }
                $lastSerial = ""
                $lastOk = $false
                continue
            }

            $lastTargetArgs = @($t.TargetArgs)
            $force = ($t.Serial -ne $lastSerial) -or (-not $lastOk)
            $sync = Ensure-AdbForward -AdbPath $adbExe -Target $t -PortNumber $effectivePort -ForceRebind:$force
            if ($sync.Ok) {
                $managedByAdb = $true
                $key = "ok:" + $t.Serial
                if ($key -ne $lastStatusKey -or $force) {
                    Write-Host ("[Watchdog] [OK] Forward tcp:" + $effectivePort + " active (" + $t.TargetLabel + ")") -ForegroundColor DarkGreen
                    $lastStatusKey = $key
                }
                $lastSerial = $t.Serial
                $lastOk = $true
            } elseif ($sync.Skipped) {
                $key = "skip:" + $sync.Owner
                if ($key -ne $lastStatusKey) {
                    Write-Host ("[Watchdog] [SKIP] tcp:" + $effectivePort + " busy by " + $sync.Owner) -ForegroundColor DarkYellow
                    $lastStatusKey = $key
                }
                $lastSerial = $t.Serial
                $lastOk = $false
            } else {
                $key = "fail:" + $t.Serial + ":" + $sync.Error
                if ($key -ne $lastStatusKey) {
                    Write-Host ("[Watchdog] [FAIL] Forward tcp:" + $effectivePort + " failed: " + $sync.Error) -ForegroundColor Red
                    $lastStatusKey = $key
                }
                $lastSerial = $t.Serial
                $lastOk = $false
            }
        } catch {
            $key = "ex:" + $_.Exception.Message
            if ($key -ne $lastStatusKey) {
                Write-Host ("[Watchdog] [FAIL] Exception: " + $_.Exception.Message) -ForegroundColor Red
                $lastStatusKey = $key
            }
            $lastOk = $false
        }
    }
} finally {
    if ($managedByAdb -and $lastTargetArgs.Count -gt 0) {
        try {
            [void](Invoke-AdbCommand -AdbPath $adbExe -Arguments ($lastTargetArgs + @("forward", "--remove", ("tcp:" + $effectivePort))) -TimeoutMs 3000)
            Write-Host ("[OK] Removed forward tcp:" + $effectivePort + " (reverse 19999 untouched).") -ForegroundColor DarkCyan
        } catch {}
    }
    if ($null -ne $mutex) {
        if ($ownsMutex) {
            try { $mutex.ReleaseMutex() } catch {}
        }
        try { $mutex.Dispose() } catch {}
    }
}
