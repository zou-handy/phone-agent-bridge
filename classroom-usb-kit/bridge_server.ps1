param(
    [string]$Serial = "",
    [switch]$ProbeOnly,
    [switch]$WithWebUI
)

$ErrorActionPreference = "Continue"
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$port = if ($env:PC_BRIDGE_PORT) { [int]$env:PC_BRIDGE_PORT } else { 19999 }
$webuiPort = if ($WithWebUI) { if ($env:AGENT_WEBUI_PORT) { [int]$env:AGENT_WEBUI_PORT } else { 8765 } } else { 0 }
$preferredSerial = if ($Serial) { $Serial.Trim() } elseif ($env:PC_BRIDGE_SERIAL) { $env:PC_BRIDGE_SERIAL.Trim() } else { "" }

$adbExe = Join-Path $scriptDir "adb.exe"
if (-not (Test-Path -LiteralPath $adbExe)) {
    $adbInPath = Get-Command "adb.exe" -ErrorAction SilentlyContinue
    if ($adbInPath) {
        $adbExe = $adbInPath.Source
    }
}

$adbHelpers = {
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
            $reason = "No online ADB device found."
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
                $note = "Multiple physical USB devices online (" + $usbList + "); selecting first USB serial " + $chosen.Serial + ' (set $env:PC_BRIDGE_SERIAL or -Serial to override)'
            } elseif ($wifiOnline.Count -eq 1) {
                $chosen = $wifiOnline[0]
                $note = "No physical USB device online; falling back to sole wireless ADB device: " + $chosen.Serial
                if ($unauthorized.Count -gt 0) {
                    $uList = ($unauthorized | ForEach-Object { $_.Serial }) -join ", "
                    $note = $note + " (unauthorized device also present: " + $uList + ")"
                }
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
                    Unauthorized = $unauthorized
                    Offline      = $offline
                    Note         = ""
                    Error        = ("Multiple wireless ADB devices online (" + $wList + ') and no physical USB device found. Plug in USB or set $env:PC_BRIDGE_SERIAL.')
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
            Unauthorized = $unauthorized
            Offline      = $offline
            Note         = $note
            Error        = ""
        }
    }

    function Sync-AdbTunnels {
        param(
            [Parameter(Mandatory = $true)][string]$AdbPath,
            [Parameter(Mandatory = $true)]$Target,
            [Parameter(Mandatory = $true)][int]$BridgePort,
            [int]$UiPort = 0,
            [switch]$ForceRebind
        )

        $tArgs      = @($Target.TargetArgs)
        $revSpec    = "tcp:" + $BridgePort
        $uiSpec     = "tcp:" + $UiPort
        $revPattern = '(^|\s)' + [regex]::Escape($revSpec) + '\s+' + [regex]::Escape($revSpec) + '(\s|$)'

        $reverseOk     = $false
        $reverseError  = ""
        $reverseReused = $false

        if (-not $ForceRebind) {
            $revListRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("reverse", "--list")) -TimeoutMs 10000
            if ($revListRes.ExitCode -eq 0 -and ($revListRes.Stdout -match $revPattern)) {
                $reverseOk = $true
                $reverseReused = $true
            }
        }

        if (-not $reverseOk) {
            $revRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("reverse", $revSpec, $revSpec)) -TimeoutMs 10000
            $revCombined = ($revRes.Stderr + "`n" + $revRes.Stdout).Trim()
            if ($revRes.ExitCode -eq 0 -and ($revCombined -notmatch '(?i)\berror:')) {
                $verifyRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("reverse", "--list")) -TimeoutMs 10000
                if ($verifyRes.ExitCode -eq 0 -and ($verifyRes.Stdout -match $revPattern)) {
                    $reverseOk = $true
                } elseif ($verifyRes.ExitCode -eq 0) {
                    $reverseOk = $false
                    $reverseError = "adb reverse exited 0 but " + $revSpec + " was not present in reverse --list"
                } else {
                    $reverseOk = $false
                    $verifyErr = ($verifyRes.Stderr + "`n" + $verifyRes.Stdout).Trim()
                    $reverseError = "adb reverse --list verify failed (exit=" + $verifyRes.ExitCode + "): " + $verifyErr
                }
            } else {
                $reverseOk = $false
                $errDetail = if ($revCombined) { "; " + $revCombined } else { "" }
                $reverseError = "exit=" + $revRes.ExitCode + $errDetail
            }
        }

        $forwardEnabled = ($UiPort -gt 0)
        $forwardOk      = $false
        $forwardError   = ""
        $forwardReused  = $false

        if ($forwardEnabled) {
            if (-not $ForceRebind -and $Target.Serial -and $Target.Serial -ne "(no serial number)") {
                $fwdPattern = '(?m)^' + [regex]::Escape($Target.Serial) + '\s+' + [regex]::Escape($uiSpec) + '\s+' + [regex]::Escape($uiSpec) + '(\s|$)'
                $fwdListRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("forward", "--list")) -TimeoutMs 10000
                if ($fwdListRes.ExitCode -eq 0 -and ($fwdListRes.Stdout -match $fwdPattern)) {
                    $forwardOk = $true
                    $forwardReused = $true
                }
            }

            if (-not $forwardOk) {
                $fwdRes = Invoke-AdbCommand -AdbPath $AdbPath -Arguments ($tArgs + @("forward", $uiSpec, $uiSpec)) -TimeoutMs 10000
                $fwdCombined = ($fwdRes.Stderr + "`n" + $fwdRes.Stdout).Trim()
                if ($fwdRes.ExitCode -eq 0 -and ($fwdCombined -notmatch '(?i)\berror:')) {
                    $forwardOk = $true
                } else {
                    $forwardOk = $false
                    $fwdErrDetail = if ($fwdCombined) { "; " + $fwdCombined } else { "" }
                    $forwardError = "exit=" + $fwdRes.ExitCode + $fwdErrDetail
                }
            }
        }

        return [PSCustomObject]@{
            ReverseOk      = $reverseOk
            ReverseError   = $reverseError
            ReverseReused  = $reverseReused
            ForwardEnabled = $forwardEnabled
            ForwardOk      = $forwardOk
            ForwardError   = $forwardError
            ForwardReused  = $forwardReused
        }
    }
}

. $adbHelpers

if (-not $ProbeOnly) {
    Write-Host "==================================================================" -ForegroundColor Cyan
    Write-Host ("  [1/2] Phone Agent -> PC USB Bridge ONLY (v1.2.0, tcp:" + $port + ")") -ForegroundColor Cyan
    Write-Host "  Decoupled: Does NOT auto-map WebUI (8765). Use 2_...bat for WebUI." -ForegroundColor DarkCyan
    Write-Host "  Compatible: Operit | DSH-Go | Termux | Claude Code | Antigravity" -ForegroundColor DarkCyan
    Write-Host "==================================================================" -ForegroundColor Cyan
}

if (-not (Test-Path -LiteralPath $adbExe)) {
    Write-Host "[FAIL] adb.exe not found in current folder or system PATH!" -ForegroundColor Red
    Write-Host "    Fix A: Download Classroom_USB_Kit zip (bundles official adb.exe) from:" -ForegroundColor Yellow
    Write-Host "           https://github.com/zou-handy/phone-agent-bridge/releases/latest" -ForegroundColor Yellow
    Write-Host "    Fix B: Copy adb.exe, AdbWinApi.dll, AdbWinUsbApi.dll from Google platform-tools here." -ForegroundColor Yellow
    if (-not $ProbeOnly) { Pause }
    exit 1
}

if ($ProbeOnly) {
    $probe = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
    Write-Host ("[Probe] adb.exe: " + $adbExe) -ForegroundColor Cyan
    if ($probe.Devices.Count -eq 0) {
        Write-Host "[Probe] Devices: (none)" -ForegroundColor Yellow
    } else {
        Write-Host ("[Probe] Devices (" + $probe.Devices.Count + "):") -ForegroundColor Cyan
        foreach ($d in $probe.Devices) {
            $metaPart = if ($d.Meta) { " meta=(" + $d.Meta + ")" } else { "" }
            Write-Host ("  - serial=" + $d.Serial + " state=" + $d.State + " transport=" + $d.Transport + $metaPart)
        }
    }
    if ($probe.Ok) {
        if ($probe.Note) { Write-Host ("[Probe] [INFO] " + $probe.Note) -ForegroundColor DarkCyan }
        Write-Host ("[Probe] [OK] Selected target: " + $probe.TargetLabel) -ForegroundColor Green
        $revCheck = Invoke-AdbCommand -AdbPath $adbExe -Arguments (@($probe.TargetArgs) + @("reverse", "--list")) -TimeoutMs 10000
        $revSummary = ($revCheck.Stdout.Trim() -replace '(\r?\n)+', ' | ')
        Write-Host ("[Probe] reverse --list (exit=" + $revCheck.ExitCode + "): " + $revSummary) -ForegroundColor Gray
        exit 0
    } else {
        Write-Host ("[Probe] [FAIL] " + $probe.Error) -ForegroundColor Red
        exit 1
    }
}

Write-Host "[1/2] Waiting for phone ADB debugging (USB preferred; tap Allow USB Debugging on phone if prompted)..." -ForegroundColor Yellow
try {
    Start-Process -FilePath $adbExe -ArgumentList "start-server" -Wait -NoNewWindow -ErrorAction SilentlyContinue
} catch {}

$target = $null
$lastWaitMsg = ""
while ($true) {
    $target = Resolve-AdbTarget -AdbPath $adbExe -PreferredSerial $preferredSerial
    if ($target.Ok) {
        break
    }
    if ($target.Error -ne $lastWaitMsg) {
        Write-Host ("[WAIT] " + $target.Error) -ForegroundColor DarkYellow
        $lastWaitMsg = $target.Error
    }
    Start-Sleep -Seconds 1
}

if ($target.Note) {
    Write-Host ("[INFO] " + $target.Note) -ForegroundColor DarkCyan
}

$tunnelRes = $null
for ($attempt = 1; $attempt -le 3; $attempt++) {
    $tunnelRes = Sync-AdbTunnels -AdbPath $adbExe -Target $target -BridgePort $port -UiPort $webuiPort -ForceRebind
    if ($tunnelRes.ReverseOk) { break }
    if ($attempt -lt 3) { Start-Sleep -Seconds 1 }
}

if ($tunnelRes.ReverseOk) {
    Write-Host ("[OK] ADB reverse tunnel active (" + $target.TargetLabel + "): Phone 127.0.0.1:" + $port + " -> PC 127.0.0.1:" + $port) -ForegroundColor Green
} else {
    Write-Host ("[FAIL] ADB reverse tunnel FAILED (" + $target.TargetLabel + "): " + $tunnelRes.ReverseError) -ForegroundColor Red
    Write-Host "       Check USB cable / ADB authorization. Watchdog will keep retrying every 2s." -ForegroundColor Yellow
}

if ($tunnelRes.ForwardEnabled) {
    if ($tunnelRes.ForwardOk) {
        Write-Host ("[OK] Optional stateless WebUI forward (" + $target.TargetLabel + "): http://127.0.0.1:" + $webuiPort + "/ (zero login residue on PC)") -ForegroundColor Cyan
    } else {
        Write-Host ("[FAIL] Optional WebUI forward failed (" + $target.TargetLabel + ", tcp:" + $webuiPort + "): " + $tunnelRes.ForwardError) -ForegroundColor Yellow
    }
} else {
    Write-Host ("[INFO] Decoupled mode: ONLY reverse tcp:" + $port + " is managed here (WebUI 8765 untouched).") -ForegroundColor DarkCyan
    Write-Host "       Use 2_...bat for Phone WebUI (8765) or pass -WithWebUI to combine." -ForegroundColor DarkGray
}

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add(("http://127.0.0.1:" + $port + "/"))
try {
    $listener.Start()
} catch {
    Write-Host ("[FAIL] Cannot bind http://127.0.0.1:" + $port + "/ : " + $_.Exception.Message) -ForegroundColor Red
    Write-Host "       Another bridge_server.ps1 instance may already be running on this port." -ForegroundColor Yellow
    Pause
    exit 1
}

$logQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
$bridgeState = [hashtable]::Synchronized(@{
    TargetArgs = @($target.TargetArgs)
    Serial     = $target.Serial
})
$stopEvent = New-Object System.Threading.ManualResetEventSlim($false)
$watchdogRunspace = [System.Management.Automation.Runspaces.RunspaceFactory]::CreateRunspace()
$watchdogRunspace.Open()
$watchdogPs = [powershell]::Create()
$watchdogPs.Runspace = $watchdogRunspace
[void]$watchdogPs.AddScript($adbHelpers.ToString())
[void]$watchdogPs.AddStatement().AddScript({
    param($adbPath, $bridgePort, $uiPort, $prefSerial, $initialSerial, $initialReverseOk, $initialForwardOk, $queue, $state, $stopEvt)
    $lastSerial = $initialSerial
    $lastReverseOk = [bool]$initialReverseOk
    $initUiState = if ($uiPort -gt 0) { [string]([bool]$initialForwardOk) } else { "off" }
    $lastStatusKey = if ($initialReverseOk) { "ok:" + $initialSerial + ":" + $initUiState } else { "" }
    while (-not $stopEvt.Wait(2000)) {
        try {
            $t = Resolve-AdbTarget -AdbPath $adbPath -PreferredSerial $prefSerial
            if (-not $t.Ok) {
                $key = "wait:" + $t.Error
                if ($key -ne $lastStatusKey) {
                    $queue.Enqueue("[Watchdog] [WAIT] " + $t.Error)
                    $lastStatusKey = $key
                }
                $lastSerial = ""
                $lastReverseOk = $false
                continue
            }

            $state["TargetArgs"] = @($t.TargetArgs)
            $state["Serial"] = $t.Serial

            $force = ($t.Serial -ne $lastSerial) -or (-not $lastReverseOk)
            $sync = Sync-AdbTunnels -AdbPath $adbPath -Target $t -BridgePort $bridgePort -UiPort $uiPort -ForceRebind:$force

            if ($sync.ReverseOk) {
                $uiState = if ($sync.ForwardEnabled) { [string]([bool]$sync.ForwardOk) } else { "off" }
                $key = "ok:" + $t.Serial + ":" + $uiState
                if ($key -ne $lastStatusKey -or $force) {
                    if ($sync.ForwardEnabled) {
                        $fwdNote = if ($sync.ForwardOk) { "WebUI forward OK" } else { "WebUI forward FAIL (" + $sync.ForwardError + ")" }
                        $queue.Enqueue("[Watchdog] [OK] Reverse tcp:" + $bridgePort + " active (" + $t.TargetLabel + "); " + $fwdNote)
                    } else {
                        $queue.Enqueue("[Watchdog] [OK] Reverse tcp:" + $bridgePort + " active (" + $t.TargetLabel + ")")
                    }
                    $lastStatusKey = $key
                }
                $lastSerial = $t.Serial
                $lastReverseOk = $true
            } else {
                $key = "fail:" + $t.Serial + ":" + $sync.ReverseError
                if ($key -ne $lastStatusKey) {
                    $queue.Enqueue("[Watchdog] [FAIL] Reverse tunnel failed (" + $t.TargetLabel + "): " + $sync.ReverseError)
                    $lastStatusKey = $key
                }
                $lastSerial = $t.Serial
                $lastReverseOk = $false
            }
        } catch {
            $key = "ex:" + $_.Exception.Message
            if ($key -ne $lastStatusKey) {
                $queue.Enqueue("[Watchdog] [FAIL] Exception: " + $_.Exception.Message)
                $lastStatusKey = $key
            }
            $lastReverseOk = $false
        }
    }
}).AddArgument($adbExe).AddArgument($port).AddArgument($webuiPort).AddArgument($preferredSerial).AddArgument($target.Serial).AddArgument($tunnelRes.ReverseOk).AddArgument($tunnelRes.ForwardOk).AddArgument($logQueue).AddArgument($bridgeState).AddArgument($stopEvent)
$watchdogHandle = $watchdogPs.BeginInvoke()

$defaultRoot = if (Test-Path -LiteralPath "D:\") { "D:\" } else { $env:USERPROFILE }
$readyTag = if ($tunnelRes.ReverseOk) { "READY" } else { "LISTENING (ADB reverse tunnel NOT active yet)" }
$readyColor = if ($tunnelRes.ReverseOk) { "Green" } else { "Yellow" }
Write-Host ("[2/2] Bridge Server " + $readyTag + " on http://127.0.0.1:" + $port + "/ (default cwd: " + $defaultRoot + ")") -ForegroundColor $readyColor
Write-Host ("      Press Q (or Ctrl+C) to stop and cleanly remove ONLY reverse tcp:" + $port + ".") -ForegroundColor Gray
Write-Host "      Unplug/replug USB anytime (2s auto-heal, USB-first)." -ForegroundColor Gray
Write-Host "------------------------------------------------------------------"

try {
    $ctxTask = $null
    while ($listener.IsListening) {
        if ($null -eq $ctxTask) {
            $ctxTask = $listener.GetContextAsync()
        }
        while (-not $ctxTask.Wait(250)) {
            $msgStr = $null
            while ($logQueue.TryDequeue([ref]$msgStr)) {
                if ($msgStr.Contains("[FAIL]")) {
                    Write-Host $msgStr -ForegroundColor Red
                } elseif ($msgStr.Contains("[WAIT]")) {
                    Write-Host $msgStr -ForegroundColor DarkYellow
                } else {
                    Write-Host $msgStr -ForegroundColor DarkGreen
                }
            }
            try {
                if (-not [Console]::IsInputRedirected -and [Console]::KeyAvailable) {
                    $keyInfo = [Console]::ReadKey($true)
                    if ($keyInfo.Key -eq [System.ConsoleKey]::Q) {
                        Write-Host ("[STOP] Q pressed. Stopping bridge and removing reverse tcp:" + $port + "...") -ForegroundColor Yellow
                        $listener.Stop()
                        break
                    }
                }
            } catch {}
            if (-not $listener.IsListening) { break }
        }
        if (-not $listener.IsListening) { break }
        $context = $ctxTask.GetAwaiter().GetResult()
        $ctxTask = $null

        $req = $context.Request
        $resp = $context.Response
        $route = $req.Url.AbsolutePath

        if ($route -eq "/pull") {
            try {
                $srcPath = $req.QueryString["path"]
                if (-not $srcPath) {
                    $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
                    $pullBody = $sr.ReadToEnd()
                    $sr.Close()
                    if ($pullBody) { $srcPath = ($pullBody | ConvertFrom-Json).path }
                }
                if (-not $srcPath -or -not ([System.IO.File]::Exists($srcPath))) {
                    $resp.StatusCode = 404
                    $errJson = [System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; stderr = ("File not found: " + $srcPath); exit_code = 1 } | ConvertTo-Json -Compress))
                    $resp.ContentType = "application/json; charset=utf-8"
                    $resp.ContentLength64 = $errJson.Length
                    $resp.OutputStream.Write($errJson, 0, $errJson.Length)
                    $resp.Close()
                    continue
                }
                $fileBytes = [System.IO.File]::ReadAllBytes($srcPath)
                Write-Host ("[Agent Pull] " + $srcPath + " (" + $fileBytes.Length + " bytes)") -ForegroundColor DarkGreen
                $resp.StatusCode = 200
                $resp.ContentType = "application/octet-stream"
                $resp.ContentLength64 = $fileBytes.Length
                $resp.OutputStream.Write($fileBytes, 0, $fileBytes.Length)
                $resp.Close()
            } catch {
                $resp.StatusCode = 500
                $errJson = [System.Text.Encoding]::UTF8.GetBytes((@{ ok = $false; stderr = $_.Exception.Message; exit_code = 1 } | ConvertTo-Json -Compress))
                $resp.ContentType = "application/json; charset=utf-8"
                $resp.ContentLength64 = $errJson.Length
                $resp.OutputStream.Write($errJson, 0, $errJson.Length)
                $resp.Close()
            }
            continue
        }

        if ($route -eq "/push") {
            $resultObj = @{ ok = $true; bytes = 0; path = ""; stderr = ""; exit_code = 0 }
            try {
                $dstPath = $null
                $b64Header = $req.Headers["X-Target-Path-B64"]
                if ($b64Header) {
                    $dstPath = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($b64Header))
                } else {
                    $dstPath = $req.QueryString["path"]
                }
                if (-not $dstPath) { throw "Missing target path header X-Target-Path-B64 or ?path=" }
                $ms = New-Object System.IO.MemoryStream
                $req.InputStream.CopyTo($ms)
                $rawBytes = $ms.ToArray()
                $ms.Close()
                $parentDir = [System.IO.Path]::GetDirectoryName($dstPath)
                if ($parentDir -and -not [System.IO.Directory]::Exists($parentDir)) {
                    [System.IO.Directory]::CreateDirectory($parentDir) | Out-Null
                }
                [System.IO.File]::WriteAllBytes($dstPath, $rawBytes)
                $resultObj.bytes = $rawBytes.Length
                $resultObj.path = $dstPath
                Write-Host ("[Agent Push] " + $dstPath + " (" + $rawBytes.Length + " bytes, zero-BOM)") -ForegroundColor DarkCyan
            } catch {
                $resultObj.ok = $false
                $resultObj.stderr = $_.Exception.ToString()
                $resultObj.exit_code = 1
            }
            $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes(($resultObj | ConvertTo-Json -Compress -Depth 4))
            $resp.ContentType = "application/json; charset=utf-8"
            $resp.ContentLength64 = $jsonBytes.Length
            $resp.OutputStream.Write($jsonBytes, 0, $jsonBytes.Length)
            $resp.Close()
            continue
        }

        $reader = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
        $body = $reader.ReadToEnd()
        $reader.Close()

        $resultObj = @{ ok = $true; stdout = ""; stderr = ""; exit_code = 0; cwd = $defaultRoot }
        try {
            if ($route -eq "/ping") {
                $resultObj.stdout = "pong from " + $env:COMPUTERNAME
            } else {
                $payload = $body | ConvertFrom-Json
                $cmd = $payload.cmd
                $cwd = if ($payload.cwd) { $payload.cwd } else { $defaultRoot }
                if (-not (Test-Path -LiteralPath $cwd)) { $cwd = $defaultRoot }
                $resultObj.cwd = $cwd
                $preview = if ($payload.preview) { $payload.preview } else { $cmd }
                Write-Host ("[Agent Exec] (" + $cwd + ") > " + $preview) -ForegroundColor Yellow

                $escapedCwd = $cwd.Replace("'", "''")
                $runner = "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8; `$OutputEncoding = [System.Text.Encoding]::UTF8; Set-Location -LiteralPath '" + $escapedCwd + "'; " + $cmd
                $encoded = [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($runner))

                $psi = New-Object System.Diagnostics.ProcessStartInfo
                $psi.FileName = "powershell.exe"
                $psi.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand " + $encoded
                $psi.RedirectStandardOutput = $true
                $psi.RedirectStandardError = $true
                $psi.UseShellExecute = $false
                $psi.CreateNoWindow = $true
                $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
                $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

                $proc = [System.Diagnostics.Process]::Start($psi)
                $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
                $stderrTask = $proc.StandardError.ReadToEndAsync()
                $proc.WaitForExit()

                $resultObj.stdout = $stdoutTask.GetAwaiter().GetResult()
                $resultObj.stderr = $stderrTask.GetAwaiter().GetResult()
                $resultObj.exit_code = $proc.ExitCode
            }
        } catch {
            $resultObj.ok = $false
            $resultObj.stderr = $_.Exception.ToString()
            $resultObj.exit_code = 1
        }

        $jsonBytes = [System.Text.Encoding]::UTF8.GetBytes(($resultObj | ConvertTo-Json -Compress -Depth 4))
        $resp.ContentType = "application/json; charset=utf-8"
        $resp.ContentLength64 = $jsonBytes.Length
        $resp.OutputStream.Write($jsonBytes, 0, $jsonBytes.Length)
        $resp.Close()
    }
} finally {
    try { $stopEvent.Set() } catch {}
    try { $watchdogPs.Stop() } catch {}
    try { $watchdogPs.Dispose() } catch {}
    try { $watchdogRunspace.Close() } catch {}
    try { $watchdogRunspace.Dispose() } catch {}
    try { $stopEvent.Dispose() } catch {}
    try { $listener.Stop() } catch {}
    try {
        $cleanupArgs = @($bridgeState["TargetArgs"])
        if ($cleanupArgs.Count -gt 0) {
            [void](Invoke-AdbCommand -AdbPath $adbExe -Arguments ($cleanupArgs + @("reverse", "--remove", ("tcp:" + $port))) -TimeoutMs 3000)
            if ($webuiPort -gt 0) {
                [void](Invoke-AdbCommand -AdbPath $adbExe -Arguments ($cleanupArgs + @("forward", "--remove", ("tcp:" + $webuiPort))) -TimeoutMs 3000)
            }
        }
    } catch {}
    Write-Host ("[OK] Bridge stopped (reverse tcp:" + $port + " removed; WebUI 8765 untouched).") -ForegroundColor DarkCyan
}
