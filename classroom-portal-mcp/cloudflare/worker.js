/**
 * Cloudflare Workers + Durable Objects Edition (`cloudflare/worker.js`)
 * Zero-VPS Serverless Classroom Portal MCP (v1.2.0):
 *   - Bind a personal custom domain in Cloudflare Dashboard -> Workers -> Settings -> Domains & Routes
 *     (avoids `*.workers.dev` DNS poisoning in Mainland China and eliminates `trycloudflare.com` 429/QUIC issues).
 *   - Single Global Coordinator Durable Object (`PortalHubDO`) holds ephemeral 6-digit PIN rooms,
 *     serves `/go` (Windows PowerShell) and `/go.py` (macOS/Linux POSIX), supports both
 *     OAuth 2.0 (RFC 8414/9728/7591 + PKCE S256) and rate-limited `POST /pair`,
 *     dispatches the 5 minimal Streamable HTTP MCP tools (`/mcp`), and proxies lossless binary files (`/files/<token>`).
 *   - Optional extra lock: set Cloudflare Worker Secret `PORTAL_ACCESS_KEY` to require `X-Portal-Key` on `POST /pair`.
 */

const SERVER_INFO = { name: "classroom-portal-mcp", version: "1.2.0" };
const MAX_ACTIVE_ROOMS = 32;
const MAX_PIN_STRIKES = 5;
const MAX_FILE_BYTES = 24 * 1024 * 1024;
const PAIR_RATE_WINDOW_MS = 60000;
const PAIR_RATE_LIMIT = 10;

const PORTAL_TOOLS = [
  {
    name: "run_command",
    description:
      "Run a foreground shell command on the paired classroom computer (default timeout 120s, max 600s). On Windows keep default `powershell` and pass `-Encoding UTF8 -LiteralPath` to `Get-Content`.",
    inputSchema: {
      type: "object",
      properties: {
        command: { type: "string" },
        cwd: { type: "string" },
        shell: { type: "string", enum: ["powershell", "pwsh", "cmd", "bash", "sh"] },
        timeout_sec: { type: "integer", minimum: 1, maximum: 600 }
      },
      required: ["command"],
      additionalProperties: false
    }
  },
  {
    name: "start_command",
    description: "Start a background command (max 4 concurrent jobs). Returns command_id and pid.",
    inputSchema: {
      type: "object",
      properties: {
        command: { type: "string" },
        cwd: { type: "string" },
        shell: { type: "string", enum: ["powershell", "pwsh", "cmd", "bash", "sh"] }
      },
      required: ["command"],
      additionalProperties: false
    }
  },
  {
    name: "read_command",
    description: "Read incremental output from a background job by offset, or omit command_id to list jobs.",
    inputSchema: {
      type: "object",
      properties: {
        command_id: { type: "string" },
        offset: { type: "integer", minimum: 0 }
      },
      additionalProperties: false
    }
  },
  {
    name: "stop_command",
    description: "Stop a background job and its process tree.",
    inputSchema: {
      type: "object",
      properties: {
        command_id: { type: "string" },
        force: { type: "boolean" }
      },
      required: ["command_id"],
      additionalProperties: false
    }
  },
  {
    name: "file_transfer_info",
    description: "Return tokenized HTTP `/files/<token>` upload/download endpoints and curl examples.",
    inputSchema: { type: "object", properties: {}, additionalProperties: false }
  }
];

// Synced verbatim from `../limb/classroom_limb.ps1` and `../limb/limb_posix.py`
const LIMB_PS1_TEMPLATE = "# Classroom Portal MCP - Zero-Residue Windows Limb (100% Pure ASCII + CRLF)\n# Battle-hardened against Seewo VDI pitfalls:\n#   1) Pure ASCII only -> immune to Windows CP936 quote/newline corruption on double-click\n#   2) UTF-8 Base64 -EncodedCommand + ReadToEndAsync() -> immune to quote traps & .NET 4KB pipe deadlock\n#   3) Outbound HTTPS :443 long-poll -> zero Windows Defender Firewall popup, zero UAC, penetrates NAT\n#   4) Pure RAM background job table + finally tree-kill -> closing window leaves 0 residue\n\n$ErrorActionPreference = \"Continue\"\n$ProgressPreference = \"SilentlyContinue\"\n[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12\n[Console]::OutputEncoding = [System.Text.Encoding]::UTF8\n\n$HubUrl = if ($env:PORTAL_HUB_URL) { $env:PORTAL_HUB_URL.TrimEnd(\"/\") } else { \"__DEFAULT_HUB_URL__\" }\nif ($HubUrl -eq (\"__\" + \"DEFAULT_HUB_URL\" + \"__\")) {\n    $HubUrl = Read-Host \"Enter Classroom Portal Hub URL (e.g. https://portal.example.com)\"\n    $HubUrl = $HubUrl.Trim().TrimEnd(\"/\")\n}\n\n$DefaultCwd = if (Test-Path -LiteralPath \"D:\\\") { \"D:\\\" } else { $env:USERPROFILE }\n$BgJobs = @{}\n\nfunction Test-BlockedSystemPath([string]$TargetPath) {\n    if (-not $TargetPath) { return $true }\n    try {\n        $full = [System.IO.Path]::GetFullPath($TargetPath).ToLowerInvariant()\n        if ($full.StartsWith(\"c:\\windows\") -or $full.StartsWith(\"c:\\program files\")) {\n            return $true\n        }\n    } catch {\n        return $true\n    }\n    return $false\n}\n\nfunction Invoke-HubJson([string]$Method, [string]$Path, [hashtable]$Headers, $BodyObj, [int]$TimeoutSec = 35) {\n    $uri = $HubUrl + $Path\n    $req = [System.Net.HttpWebRequest]::Create($uri)\n    $req.Method = $Method\n    $req.Timeout = $TimeoutSec * 1000\n    $req.ReadWriteTimeout = $TimeoutSec * 1000\n    $req.KeepAlive = $true\n    if ($Headers) {\n        foreach ($k in $Headers.Keys) {\n            $req.Headers[$k] = $Headers[$k]\n        }\n    }\n    if ($null -ne $BodyObj) {\n        $jsonStr = $BodyObj | ConvertTo-Json -Compress -Depth 8\n        $bytes = [System.Text.Encoding]::UTF8.GetBytes($jsonStr)\n        $req.ContentType = \"application/json; charset=utf-8\"\n        $req.ContentLength = $bytes.Length\n        $reqStream = $req.GetRequestStream()\n        $reqStream.Write($bytes, 0, $bytes.Length)\n        $reqStream.Close()\n    }\n    $resp = $req.GetResponse()\n    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)\n    $txt = $sr.ReadToEnd()\n    $sr.Close()\n    $resp.Close()\n    if (-not $txt) { return @{} }\n    return ($txt | ConvertFrom-Json)\n}\n\nfunction Build-PowerShellEncoded([string]$CmdText, [string]$WorkDir) {\n    $safeCwd = $WorkDir.Replace(\"'\", \"''\")\n    $runner = \"`$ProgressPreference = 'SilentlyContinue'; [Console]::OutputEncoding = [System.Text.Encoding]::UTF8; `$OutputEncoding = [System.Text.Encoding]::UTF8; Set-Location -LiteralPath '\" + $safeCwd + \"'; \" + $CmdText\n    return [System.Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($runner))\n}\n\nfunction Run-ForegroundCommand($ArgsObj) {\n    $cmd = [string]$ArgsObj.command\n    $cwd = if ($ArgsObj.cwd -and (Test-Path -LiteralPath ([string]$ArgsObj.cwd))) { [string]$ArgsObj.cwd } else { $DefaultCwd }\n    $shell = if ($ArgsObj.shell) { ([string]$ArgsObj.shell).ToLowerInvariant() } else { \"powershell\" }\n    $timeoutSec = if ($ArgsObj.timeout_sec) { [int]$ArgsObj.timeout_sec } else { 120 }\n    if ($timeoutSec -lt 1) { $timeoutSec = 1 }\n    if ($timeoutSec -gt 600) { $timeoutSec = 600 }\n\n    Write-Host (\"[RUN] (\" + $cwd + \") > \" + $cmd) -ForegroundColor Yellow\n\n    $psi = New-Object System.Diagnostics.ProcessStartInfo\n    if ($shell -eq \"cmd\") {\n        $psi.FileName = \"cmd.exe\"\n        $psi.Arguments = \"/d /s /c chcp 65001 >nul & \" + $cmd\n        $psi.WorkingDirectory = $cwd\n    } else {\n        $exe = if ($shell -eq \"pwsh\" -and (Get-Command \"pwsh.exe\" -ErrorAction SilentlyContinue)) { \"pwsh.exe\" } else { \"powershell.exe\" }\n        $psi.FileName = $exe\n        $psi.Arguments = \"-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \" + (Build-PowerShellEncoded $cmd $cwd)\n    }\n    $psi.RedirectStandardOutput = $true\n    $psi.RedirectStandardError = $true\n    $psi.UseShellExecute = $false\n    $psi.CreateNoWindow = $true\n    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8\n    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8\n\n    $proc = [System.Diagnostics.Process]::Start($psi)\n    $outTask = $proc.StandardOutput.ReadToEndAsync()\n    $errTask = $proc.StandardError.ReadToEndAsync()\n\n    $finished = $proc.WaitForExit($timeoutSec * 1000)\n    if (-not $finished) {\n        & taskkill.exe /T /F /PID $proc.Id 2>$null | Out-Null\n        return @{\n            ok = $false\n            timed_out = $true\n            exit_code = -1\n            cwd = $cwd\n            stdout = \"\"\n            stderr = (\"Command timed out after \" + $timeoutSec + \"s (tree killed).\")\n        }\n    }\n    $stdout = $outTask.GetAwaiter().GetResult()\n    $stderr = $errTask.GetAwaiter().GetResult()\n    return @{\n        ok = ($proc.ExitCode -eq 0)\n        exit_code = $proc.ExitCode\n        cwd = $cwd\n        stdout = $stdout\n        stderr = $stderr\n    }\n}\n\nfunction Start-BackgroundJob($ArgsObj) {\n    $activeCount = 0\n    foreach ($j in $BgJobs.Values) {\n        if (-not $j.Proc.HasExited) { $activeCount += 1 }\n    }\n    if ($activeCount -ge 4) {\n        return @{ ok = $false; error = \"Max 4 concurrent background commands reached. Call stop_command first.\" }\n    }\n    $cmd = [string]$ArgsObj.command\n    $cwd = if ($ArgsObj.cwd -and (Test-Path -LiteralPath ([string]$ArgsObj.cwd))) { [string]$ArgsObj.cwd } else { $DefaultCwd }\n    $jobId = \"cmd_\" + ([guid]::NewGuid().ToString(\"N\").Substring(0, 8))\n    $outFile = Join-Path $env:TEMP (\"portal_\" + $jobId + \".log\")\n\n    $wrapped = \"& { \" + $cmd + \" } *>&1 | Out-File -FilePath '\" + $outFile.Replace(\"'\", \"''\") + \"' -Encoding utf8\"\n    $psi = New-Object System.Diagnostics.ProcessStartInfo\n    $psi.FileName = \"powershell.exe\"\n    $psi.Arguments = \"-NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand \" + (Build-PowerShellEncoded $wrapped $cwd)\n    $psi.UseShellExecute = $false\n    $psi.CreateNoWindow = $true\n\n    $proc = [System.Diagnostics.Process]::Start($psi)\n    $BgJobs[$jobId] = @{\n        Id = $jobId\n        Pid = $proc.Id\n        Command = $cmd\n        Cwd = $cwd\n        Proc = $proc\n        LogFile = $outFile\n        StartedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()\n    }\n    Write-Host (\"[BG-START] \" + $jobId + \" (PID \" + $proc.Id + \") > \" + $cmd) -ForegroundColor Cyan\n    return @{ ok = $true; command_id = $jobId; pid = $proc.Id; cwd = $cwd }\n}\n\nfunction Read-BackgroundJob($ArgsObj) {\n    $cid = if ($ArgsObj.command_id) { [string]$ArgsObj.command_id } else { \"\" }\n    if (-not $cid) {\n        $list = @()\n        foreach ($j in $BgJobs.Values) {\n            $running = (-not $j.Proc.HasExited)\n            $list += @{\n                command_id = $j.Id\n                pid = $j.Pid\n                running = $running\n                exit_code = if ($running) { $null } else { $j.Proc.ExitCode }\n                command = $j.Command\n            }\n        }\n        return @{ ok = $true; jobs = $list }\n    }\n    if (-not $BgJobs.ContainsKey($cid)) {\n        return @{ ok = $false; error = (\"Unknown command_id: \" + $cid) }\n    }\n    $j = $BgJobs[$cid]\n    $offset = if ($ArgsObj.offset) { [int]$ArgsObj.offset } else { 0 }\n    if ($offset -lt 0) { $offset = 0 }\n    $content = \"\"\n    if (Test-Path -LiteralPath $j.LogFile) {\n        try {\n            $fs = [System.IO.File]::Open($j.LogFile, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)\n            $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)\n            $content = $sr.ReadToEnd()\n            $sr.Close()\n            $fs.Close()\n        } catch {}\n    }\n    $slice = if ($offset -lt $content.Length) { $content.Substring($offset) } else { \"\" }\n    $running = (-not $j.Proc.HasExited)\n    return @{\n        ok = $true\n        command_id = $cid\n        pid = $j.Pid\n        running = $running\n        exit_code = if ($running) { $null } else { $j.Proc.ExitCode }\n        output = $slice\n        next_offset = $content.Length\n    }\n}\n\nfunction Stop-BackgroundJob($ArgsObj) {\n    $cid = [string]$ArgsObj.command_id\n    if (-not $BgJobs.ContainsKey($cid)) {\n        return @{ ok = $false; error = (\"Unknown command_id: \" + $cid) }\n    }\n    $j = $BgJobs[$cid]\n    if (-not $j.Proc.HasExited) {\n        & taskkill.exe /T /F /PID $j.Pid 2>$null | Out-Null\n    }\n    if (Test-Path -LiteralPath $j.LogFile) {\n        Remove-Item -LiteralPath $j.LogFile -Force -ErrorAction SilentlyContinue\n    }\n    $BgJobs.Remove($cid)\n    Write-Host (\"[BG-STOP] \" + $cid) -ForegroundColor DarkYellow\n    return @{ ok = $true; stopped = $cid }\n}\n\nfunction Resolve-WorkspacePath([string]$RawPath) {\n    if ([System.IO.Path]::IsPathRooted($RawPath)) {\n        return [System.IO.Path]::GetFullPath($RawPath)\n    }\n    return [System.IO.Path]::GetFullPath((Join-Path $DefaultCwd $RawPath))\n}\n\n$script:LimbSecret = \"\"\n$script:RoomId = \"\"\n$script:CurrentPin = \"\"\n$script:McpUrl = \"\"\n\nfunction Register-WithHub {\n    $osVer = [System.Environment]::OSVersion.VersionString\n    $reg = Invoke-HubJson \"POST\" \"/limb/register\" @{} @{\n        hostname = $env:COMPUTERNAME\n        os_info = $osVer\n        default_cwd = $DefaultCwd\n    } 15\n\n    if (-not $reg -or -not $reg.ok) {\n        return $false\n    }\n\n    $script:LimbSecret = [string]$reg.limb_secret\n    $script:RoomId = [string]$reg.room_id\n    $script:CurrentPin = [string]$reg.pin_formatted\n    $script:McpUrl = [string]$reg.mcp_endpoint\n\n    Write-Host \"\"\n    Write-Host (\"  [6-DIGIT PAIRING PIN]  >>>  \" + $script:CurrentPin + \"  <<<\") -ForegroundColor Green\n    Write-Host (\"  [MCP CONNECTOR URL]    \" + $script:McpUrl) -ForegroundColor Gray\n    Write-Host (\"  [DEFAULT WORKSPACE]    \" + $DefaultCwd) -ForegroundColor Gray\n    Write-Host \"  Close this window when class ends -> instant self-destruct (0 residue).\" -ForegroundColor DarkGray\n    Write-Host \"------------------------------------------------------------------\"\n    return $true\n}\n\nWrite-Host \"==================================================================\" -ForegroundColor Cyan\nWrite-Host \"  Classroom Portal MCP - Zero-Residue Temporary Limb (v1.0.0)\" -ForegroundColor Cyan\nWrite-Host \"  5 Minimal Tools + OAuth 2.0 + 6-Digit Screen PIN | 0 Account Residue\" -ForegroundColor DarkCyan\nWrite-Host \"==================================================================\" -ForegroundColor Cyan\n\n$initOk = $false\ntry {\n    $initOk = Register-WithHub\n} catch {\n    $initOk = $false\n}\nif (-not $initOk) {\n    Write-Host (\"[!] Failed to register with Hub: \" + $HubUrl) -ForegroundColor Red\n    exit 1\n}\n\n$backoffSec = 2\n$failCount = 0\n\ntry {\n    while ($true) {\n        try {\n            $poll = Invoke-HubJson \"POST\" \"/limb/poll\" @{ \"X-Limb-Secret\" = $script:LimbSecret } @{} 35\n            $backoffSec = 2\n            $failCount = 0\n        } catch {\n            $ex = $_.Exception\n            $webEx = if ($ex -is [System.Net.WebException]) { $ex } elseif ($ex.InnerException -is [System.Net.WebException]) { $ex.InnerException } else { $null }\n            $statusCode = 0\n            if ($webEx -and $webEx.Response) {\n                try { $statusCode = [int]([System.Net.HttpWebResponse]$webEx.Response).StatusCode } catch {}\n                try { $webEx.Response.Close() } catch {}\n            }\n            if ($statusCode -eq 404) {\n                Write-Host \"[WARN] Hub returned HTTP 404 (room expired or Hub restarted). Re-registering new room...\" -ForegroundColor Yellow\n                $reRegOk = $false\n                try {\n                    $reRegOk = Register-WithHub\n                } catch {\n                    $reRegOk = $false\n                }\n                if ($reRegOk) {\n                    $backoffSec = 2\n                    $failCount = 0\n                } else {\n                    Start-Sleep -Seconds $backoffSec\n                    $backoffSec = [Math]::Min($backoffSec * 2, 30)\n                }\n                continue\n            }\n            $failCount += 1\n            if ($failCount -eq 1 -or ($failCount % 3) -eq 0) {\n                $errDetail = if ($statusCode -gt 0) { \"HTTP \" + $statusCode } else { $ex.Message }\n                Write-Host (\"[WARN] Poll failed (\" + $errDetail + \") - retrying in \" + $backoffSec + \"s...\") -ForegroundColor DarkYellow\n            }\n            Start-Sleep -Seconds $backoffSec\n            $backoffSec = [Math]::Min($backoffSec * 2, 30)\n            continue\n        }\n        if (-not $poll.ok) {\n            Write-Host \"[WARN] Hub reported room closed. Re-registering new room...\" -ForegroundColor Yellow\n            $reRegOk = $false\n            try {\n                $reRegOk = Register-WithHub\n            } catch {\n                $reRegOk = $false\n            }\n            if ($reRegOk) {\n                $backoffSec = 2\n                $failCount = 0\n                continue\n            }\n            Write-Host \"[!] Room closed on Hub and re-registration failed. Exiting.\" -ForegroundColor Yellow\n            break\n        }\n        if ($poll.pin_note -and $poll.pin_formatted -ne $script:CurrentPin) {\n            $script:CurrentPin = [string]$poll.pin_formatted\n            Write-Host (\"[PIN ROTATED] (\" + $poll.pin_note + \") New Next-Client PIN: >>> \" + $script:CurrentPin + \" <<<\") -ForegroundColor Cyan\n        }\n        if ($poll.tasks) {\n            foreach ($t in $poll.tasks) {\n                $tid = [string]$t.task_id\n                $op = [string]$t.op\n                $pl = $t.payload\n                $res = @{ ok = $false; error = \"Unhandled op\" }\n                try {\n                    if ($op -eq \"run_command\") {\n                        $res = Run-ForegroundCommand $pl\n                    } elseif ($op -eq \"start_command\") {\n                        $res = Start-BackgroundJob $pl\n                    } elseif ($op -eq \"read_command\") {\n                        $res = Read-BackgroundJob $pl\n                    } elseif ($op -eq \"stop_command\") {\n                        $res = Stop-BackgroundJob $pl\n                    } elseif ($op -eq \"file_read\") {\n                        $fp = Resolve-WorkspacePath ([string]$pl.path)\n                        if (Test-BlockedSystemPath $fp) {\n                            $res = @{ ok = $false; error = \"Blocked system path\" }\n                        } elseif (-not [System.IO.File]::Exists($fp)) {\n                            $res = @{ ok = $false; error = (\"File not found: \" + $fp) }\n                        } else {\n                            $raw = [System.IO.File]::ReadAllBytes($fp)\n                            Write-Host (\"[FILE-GET] \" + $fp + \" (\" + $raw.Length + \" B)\") -ForegroundColor DarkGreen\n                            $res = @{ ok = $true; bytes = $raw.Length; data_b64 = [System.Convert]::ToBase64String($raw) }\n                        }\n                    } elseif ($op -eq \"file_write\") {\n                        $fp = Resolve-WorkspacePath ([string]$pl.path)\n                        if (Test-BlockedSystemPath $fp) {\n                            $res = @{ ok = $false; error = \"Blocked system path\" }\n                        } else {\n                            $dir = [System.IO.Path]::GetDirectoryName($fp)\n                            if ($dir -and -not [System.IO.Directory]::Exists($dir)) {\n                                [System.IO.Directory]::CreateDirectory($dir) | Out-Null\n                            }\n                            $raw = [System.Convert]::FromBase64String([string]$pl.data_b64)\n                            [System.IO.File]::WriteAllBytes($fp, $raw)\n                            Write-Host (\"[FILE-PUT] \" + $fp + \" (\" + $raw.Length + \" B, zero-BOM)\") -ForegroundColor DarkCyan\n                            $res = @{ ok = $true; path = $fp; bytes = $raw.Length }\n                        }\n                    } elseif ($op -eq \"file_delete\") {\n                        $fp = Resolve-WorkspacePath ([string]$pl.path)\n                        if (Test-BlockedSystemPath $fp) {\n                            $res = @{ ok = $false; error = \"Blocked system path\" }\n                        } else {\n                            if ([System.IO.File]::Exists($fp)) { [System.IO.File]::Delete($fp) }\n                            $res = @{ ok = $true; deleted = $fp }\n                        }\n                    }\n                } catch {\n                    $res = @{ ok = $false; error = $_.Exception.Message }\n                }\n                foreach ($delay in @(1, 3, 6)) {\n                    try {\n                        Invoke-HubJson \"POST\" \"/limb/reply\" @{ \"X-Limb-Secret\" = $script:LimbSecret } @{ task_id = $tid; result = $res } 30 | Out-Null\n                        break\n                    } catch {\n                        Write-Host (\"[WARN] /limb/reply failed (\" + $_.Exception.Message + \") - retrying in \" + $delay + \"s...\") -ForegroundColor DarkYellow\n                        Start-Sleep -Seconds $delay\n                    }\n                }\n            }\n        }\n    }\n} finally {\n    foreach ($j in $BgJobs.Values) {\n        try {\n            if (-not $j.Proc.HasExited) { & taskkill.exe /T /F /PID $j.Pid 2>$null | Out-Null }\n            if (Test-Path -LiteralPath $j.LogFile) { Remove-Item -LiteralPath $j.LogFile -Force -ErrorAction SilentlyContinue }\n        } catch {}\n    }\n    try {\n        if ($script:LimbSecret) {\n            Invoke-HubJson \"POST\" \"/limb/disconnect\" @{ \"X-Limb-Secret\" = $script:LimbSecret } @{} 5 | Out-Null\n        }\n    } catch {}\n}\n";
const LIMB_PY_TEMPLATE = "#!/usr/bin/env python3\n\"\"\"\nCross-platform POSIX Limb (`limb_posix.py`) for Classroom Portal MCP.\nUsed on Linux/macOS lab machines (`curl -fsSL https://<host>/go.py | python3 -`)\nand for real end-to-end automated integration verification.\n\"\"\"\nimport argparse\nimport base64\nimport json\nimport os\nimport platform\nimport secrets\nimport signal\nimport socket\nimport subprocess\nimport sys\nimport tempfile\nimport time\nimport urllib.error\nimport urllib.request\nfrom pathlib import Path\n\nBLOCKED_PREFIXES = (\"/etc/shadow\", \"/etc/gshadow\", \"/proc/kcore\")\n\n\ndef http_json(hub_url: str, path: str, body: dict = None, headers: dict = None, timeout: float = 35.0) -> dict:\n    data = json.dumps(body or {}).encode(\"utf-8\")\n    hdrs = {\"Content-Type\": \"application/json; charset=utf-8\"}\n    if headers:\n        hdrs.update(headers)\n    req = urllib.request.Request(hub_url.rstrip(\"/\") + path, data=data, headers=hdrs, method=\"POST\")\n    with urllib.request.urlopen(req, timeout=timeout) as r:\n        raw = r.read().decode(\"utf-8\", errors=\"replace\")\n    return json.loads(raw) if raw else {}\n\n\nclass PosixLimb:\n    def __init__(self, hub_url: str, default_cwd: str):\n        self.hub_url = hub_url.rstrip(\"/\")\n        self.default_cwd = str(Path(default_cwd).resolve())\n        self.bg_jobs: dict[str, dict] = {}\n        self.limb_secret = \"\"\n        self.pin = \"\"\n        self.running = True\n\n    def _resolve_path(self, raw_path: str) -> Path:\n        p = Path(raw_path)\n        if not p.is_absolute():\n            p = Path(self.default_cwd) / p\n        resolved = p.resolve()\n        for bp in BLOCKED_PREFIXES:\n            if str(resolved).startswith(bp):\n                raise PermissionError(f\"Blocked sensitive path: {resolved}\")\n        return resolved\n\n    def run_foreground(self, args: dict) -> dict:\n        cmd = str(args.get(\"command\") or \"\")\n        cwd = str(args.get(\"cwd\") or self.default_cwd)\n        if not os.path.isdir(cwd):\n            cwd = self.default_cwd\n        timeout_sec = max(1, min(600, int(args.get(\"timeout_sec\") or 120)))\n        shell_bin = \"/bin/bash\" if os.path.exists(\"/bin/bash\") else \"/bin/sh\"\n        p = subprocess.Popen(\n            [shell_bin, \"-c\", cmd],\n            cwd=cwd,\n            stdout=subprocess.PIPE,\n            stderr=subprocess.PIPE,\n            text=True,\n            encoding=\"utf-8\",\n            errors=\"replace\",\n            start_new_session=True,\n        )\n        try:\n            out, err = p.communicate(timeout=timeout_sec)\n            return {\"ok\": p.returncode == 0, \"exit_code\": p.returncode, \"cwd\": cwd, \"stdout\": out, \"stderr\": err}\n        except subprocess.TimeoutExpired:\n            try:\n                os.killpg(p.pid, signal.SIGKILL)\n            except ProcessLookupError:\n                pass\n            p.communicate()\n            return {\"ok\": False, \"timed_out\": True, \"exit_code\": -1, \"cwd\": cwd, \"stdout\": \"\", \"stderr\": f\"Timed out after {timeout_sec}s\"}\n\n    def start_bg(self, args: dict) -> dict:\n        active = sum(1 for j in self.bg_jobs.values() if j[\"proc\"].poll() is None)\n        if active >= 4:\n            return {\"ok\": False, \"error\": \"Max 4 concurrent background commands reached.\"}\n        cmd = str(args.get(\"command\") or \"\")\n        cwd = str(args.get(\"cwd\") or self.default_cwd)\n        if not os.path.isdir(cwd):\n            cwd = self.default_cwd\n        cid = \"cmd_\" + secrets.token_hex(4)\n        log_fd, log_path = tempfile.mkstemp(prefix=f\"portal_{cid}_\", suffix=\".log\")\n        log_file = os.fdopen(log_fd, \"wb\")\n        shell_bin = \"/bin/bash\" if os.path.exists(\"/bin/bash\") else \"/bin/sh\"\n        proc = subprocess.Popen(\n            [shell_bin, \"-c\", cmd],\n            cwd=cwd,\n            stdout=log_file,\n            stderr=subprocess.STDOUT,\n            start_new_session=True,\n        )\n        log_file.close()\n        self.bg_jobs[cid] = {\"id\": cid, \"pid\": proc.pid, \"command\": cmd, \"cwd\": cwd, \"proc\": proc, \"log_path\": log_path}\n        return {\"ok\": True, \"command_id\": cid, \"pid\": proc.pid, \"cwd\": cwd}\n\n    def read_bg(self, args: dict) -> dict:\n        cid = str(args.get(\"command_id\") or \"\").strip()\n        if not cid:\n            jobs = []\n            for j in self.bg_jobs.values():\n                rc = j[\"proc\"].poll()\n                jobs.append({\"command_id\": j[\"id\"], \"pid\": j[\"pid\"], \"running\": rc is None, \"exit_code\": rc, \"command\": j[\"command\"]})\n            return {\"ok\": True, \"jobs\": jobs}\n        j = self.bg_jobs.get(cid)\n        if not j:\n            return {\"ok\": False, \"error\": f\"Unknown command_id: {cid}\"}\n        offset = max(0, int(args.get(\"offset\") or 0))\n        txt = Path(j[\"log_path\"]).read_text(\"utf-8\", errors=\"replace\") if os.path.exists(j[\"log_path\"]) else \"\"\n        rc = j[\"proc\"].poll()\n        return {\n            \"ok\": True,\n            \"command_id\": cid,\n            \"pid\": j[\"pid\"],\n            \"running\": rc is None,\n            \"exit_code\": rc,\n            \"output\": txt[offset:],\n            \"next_offset\": len(txt),\n        }\n\n    def stop_bg(self, args: dict) -> dict:\n        cid = str(args.get(\"command_id\") or \"\").strip()\n        j = self.bg_jobs.pop(cid, None)\n        if not j:\n            return {\"ok\": False, \"error\": f\"Unknown command_id: {cid}\"}\n        if j[\"proc\"].poll() is None:\n            try:\n                os.killpg(j[\"proc\"].pid, signal.SIGKILL)\n            except ProcessLookupError:\n                pass\n            j[\"proc\"].wait(timeout=3)\n        if os.path.exists(j[\"log_path\"]):\n            os.remove(j[\"log_path\"])\n        return {\"ok\": True, \"stopped\": cid}\n\n    def handle_task(self, op: str, pl: dict) -> dict:\n        if op == \"run_command\":\n            return self.run_foreground(pl)\n        if op == \"start_command\":\n            return self.start_bg(pl)\n        if op == \"read_command\":\n            return self.read_bg(pl)\n        if op == \"stop_command\":\n            return self.stop_bg(pl)\n        if op == \"file_read\":\n            fp = self._resolve_path(str(pl.get(\"path\") or \"\"))\n            if not fp.is_file():\n                return {\"ok\": False, \"error\": f\"File not found: {fp}\"}\n            raw = fp.read_bytes()\n            return {\"ok\": True, \"bytes\": len(raw), \"data_b64\": base64.b64encode(raw).decode(\"ascii\")}\n        if op == \"file_write\":\n            fp = self._resolve_path(str(pl.get(\"path\") or \"\"))\n            fp.parent.mkdir(parents=True, exist_ok=True)\n            raw = base64.b64decode(str(pl.get(\"data_b64\") or \"\"))\n            fp.write_bytes(raw)\n            return {\"ok\": True, \"path\": str(fp), \"bytes\": len(raw)}\n        if op == \"file_delete\":\n            fp = self._resolve_path(str(pl.get(\"path\") or \"\"))\n            if fp.is_file():\n                fp.unlink()\n            return {\"ok\": True, \"deleted\": str(fp)}\n        return {\"ok\": False, \"error\": f\"Unknown op: {op}\"}\n\n    def cleanup(self):\n        for cid in list(self.bg_jobs.keys()):\n            try:\n                self.stop_bg({\"command_id\": cid})\n            except Exception:\n                pass\n        if self.limb_secret:\n            try:\n                http_json(self.hub_url, \"/limb/disconnect\", {}, {\"X-Limb-Secret\": self.limb_secret}, timeout=5.0)\n            except Exception:\n                pass\n\n    def register(self, ready_file: str = \"\") -> dict:\n        reg = http_json(\n            self.hub_url,\n            \"/limb/register\",\n            {\n                \"hostname\": socket.gethostname(),\n                \"os_info\": f\"{platform.system()} {platform.release()}\",\n                \"default_cwd\": self.default_cwd,\n            },\n            timeout=10.0,\n        )\n        self.limb_secret = reg[\"limb_secret\"]\n        self.pin = reg[\"pin\"]\n        print(f\"[6-DIGIT PAIRING PIN] >>> {reg['pin_formatted']} <<< (MCP: {reg['mcp_endpoint']})\", flush=True)\n        if ready_file:\n            Path(ready_file).write_text(json.dumps(reg), encoding=\"utf-8\")\n        return reg\n\n    def serve(self, ready_file: str = \"\"):\n        self.register(ready_file=ready_file)\n        backoff_steps = (1.0, 2.0, 4.0, 8.0, 15.0, 30.0)\n        fail_idx = 0\n\n        try:\n            while self.running:\n                try:\n                    poll = http_json(self.hub_url, \"/limb/poll\", {}, {\"X-Limb-Secret\": self.limb_secret}, timeout=32.0)\n                    fail_idx = 0\n                except urllib.error.HTTPError as e:\n                    if e.code == 404 and self.running:\n                        print(\"[WARN] Hub returned HTTP 404 (room expired or Hub restarted). Re-registering new room...\", flush=True)\n                        try:\n                            self.register(ready_file=ready_file)\n                            fail_idx = 0\n                        except Exception as reg_err:\n                            delay = backoff_steps[min(fail_idx, len(backoff_steps) - 1)]\n                            fail_idx += 1\n                            print(f\"[WARN] Re-registration failed ({reg_err}) — retrying in {delay:.0f}s...\", flush=True)\n                            time.sleep(delay)\n                        continue\n                    delay = backoff_steps[min(fail_idx, len(backoff_steps) - 1)]\n                    fail_idx += 1\n                    print(f\"[WARN] Poll failed (HTTP {e.code}) — retrying in {delay:.0f}s...\", flush=True)\n                    time.sleep(delay)\n                    continue\n                except Exception as e:\n                    delay = backoff_steps[min(fail_idx, len(backoff_steps) - 1)]\n                    fail_idx += 1\n                    if fail_idx == 1 or fail_idx % 3 == 0:\n                        print(f\"[WARN] Poll failed ({e}) — retrying in {delay:.0f}s...\", flush=True)\n                    time.sleep(delay)\n                    continue\n                if not poll.get(\"ok\"):\n                    if self.running:\n                        print(\"[WARN] Hub reported room closed. Re-registering new room...\", flush=True)\n                        try:\n                            self.register(ready_file=ready_file)\n                            fail_idx = 0\n                            continue\n                        except Exception:\n                            pass\n                    break\n                self.pin = poll.get(\"pin\", self.pin)\n                for task in poll.get(\"tasks\") or []:\n                    tid = task[\"task_id\"]\n                    try:\n                        res = self.handle_task(task[\"op\"], task.get(\"payload\") or {})\n                    except Exception as e:\n                        res = {\"ok\": False, \"error\": str(e)}\n                    for delay in (1.0, 3.0, 6.0):\n                        try:\n                            http_json(self.hub_url, \"/limb/reply\", {\"task_id\": tid, \"result\": res}, {\"X-Limb-Secret\": self.limb_secret}, timeout=20.0)\n                            break\n                        except Exception as e:\n                            if not self.running:\n                                break\n                            print(f\"[WARN] /limb/reply failed ({e}) — retrying in {delay:.0f}s...\", flush=True)\n                            time.sleep(delay)\n        finally:\n            self.cleanup()\n\n\ndef main():\n    default_url = os.environ.get(\"PORTAL_HUB_URL\", \"__DEFAULT_HUB_URL__\")\n    if default_url == \"__\" + \"DEFAULT_HUB_URL\" + \"__\":\n        default_url = \"http://127.0.0.1:8787\"\n    ap = argparse.ArgumentParser()\n    ap.add_argument(\"--hub\", default=default_url)\n    ap.add_argument(\"--cwd\", default=os.getcwd())\n    ap.add_argument(\"--ready-file\", default=\"\")\n    args = ap.parse_args()\n\n    limb = PosixLimb(args.hub, args.cwd)\n\n    def _on_term(*_):\n        limb.running = False\n        raise SystemExit(0)\n\n    signal.signal(signal.SIGTERM, _on_term)\n    try:\n        limb.serve(ready_file=args.ready_file)\n    except (KeyboardInterrupt, SystemExit):\n        pass\n\n\nif __name__ == \"__main__\":\n    main()\n";

async function sha256Hex(input) {
  const data = typeof input === "string" ? new TextEncoder().encode(input) : input;
  const buf = await crypto.subtle.digest("SHA-256", data);
  return [...new Uint8Array(buf)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

async function sha256Base64Url(str) {
  const buf = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(str));
  let b64 = bytesToBase64(new Uint8Array(buf));
  return b64.replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
}

function bytesToBase64(bytes) {
  const chunkSize = 0x8000;
  let binary = "";
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const slice = bytes.subarray(i, i + chunkSize);
    binary += String.fromCharCode.apply(null, slice);
  }
  return btoa(binary);
}

function base64ToBytes(b64) {
  const clean = String(b64 || "").replace(/\s+/g, "");
  if (!clean) return new Uint8Array(0);
  const bin = atob(clean);
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function decodeBase64Utf8(b64) {
  return new TextDecoder("utf-8", { fatal: true }).decode(base64ToBytes(b64));
}

function timingSafeEqualStr(a, b) {
  const ab = new TextEncoder().encode(String(a || ""));
  const bb = new TextEncoder().encode(String(b || ""));
  if (ab.length !== bb.length) return false;
  let diff = 0;
  for (let i = 0; i < ab.length; i++) diff |= ab[i] ^ bb[i];
  return diff === 0;
}

function escapeHtml(str) {
  return String(str || "")
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&#39;");
}

function buildContentDisposition(targetPath) {
  const norm = String(targetPath || "").replace(/\\/g, "/");
  const segs = norm.split("/").filter(Boolean);
  const fname = segs.length ? segs[segs.length - 1] : "download.bin";
  let asciiName = "";
  for (const ch of fname) {
    const code = ch.charCodeAt(0);
    asciiName += code >= 32 && code < 127 && ch !== '"' && ch !== "\\" && ch !== ";" ? ch : "_";
  }
  asciiName = asciiName.replace(/^_+|_+$/g, "") || "download.bin";
  if (asciiName === fname) {
    return `attachment; filename="${asciiName}"`;
  }
  const utf8Name = encodeURIComponent(fname).replace(/[!'()*]/g, (c) => "%" + c.charCodeAt(0).toString(16).toUpperCase());
  return `attachment; filename="${asciiName}"; filename*=UTF-8''${utf8Name}`;
}

function randHex(bytes = 16) {
  const arr = new Uint8Array(bytes);
  crypto.getRandomValues(arr);
  return [...arr].map((b) => b.toString(16).padStart(2, "0")).join("");
}

function genPin(existing) {
  for (let i = 0; i < 64; i++) {
    const arr = new Uint32Array(1);
    crypto.getRandomValues(arr);
    const pin = String((arr[0] % 900000) + 100000);
    if (!existing.has(pin)) return pin;
  }
  return String(Math.floor(100000 + Math.random() * 900000));
}

function corsHeaders() {
  return {
    "Access-Control-Allow-Origin": "*",
    "Access-Control-Allow-Methods": "GET, POST, PUT, DELETE, OPTIONS",
    "Access-Control-Allow-Headers": "Content-Type, Authorization, Mcp-Session-Id, mcp-protocol-version, X-Target-Path-B64, X-Portal-Key",
    "Access-Control-Expose-Headers": "Mcp-Session-Id, X-SHA256, Content-Disposition",
    "Cache-Control": "no-store"
  };
}

function jsonResp(status, obj, extra = {}) {
  return new Response(JSON.stringify(obj), {
    status,
    headers: { "Content-Type": "application/json; charset=utf-8", ...corsHeaders(), ...extra }
  });
}

export class PortalHubDO {
  constructor(state, env) {
    this.state = state;
    this.env = env || {};
    this.rooms = new Map();
    this.pinToRoom = new Map();
    this.secretToRoom = new Map();
    this.clients = new Map();
    this.codes = new Map();
    this.tokens = new Map();
    this.pairRateMap = new Map();
  }

  gc() {
    const now = Date.now();
    for (const [rid, r] of this.rooms) {
      const ttl = r.inflight.size > 0 ? 660000 : 300000;
      if (now - r.lastSeen > ttl) this.destroyRoom(rid, "idle_ttl");
    }
    for (const [c, v] of this.codes) {
      if (v.exp < now) this.codes.delete(c);
    }
    for (const [th, t] of this.tokens) {
      if ((t.exp && t.exp < now) || !this.rooms.has(t.roomId)) this.tokens.delete(th);
    }
    for (const [ip, hits] of this.pairRateMap) {
      const recent = hits.filter((ts) => now - ts < PAIR_RATE_WINDOW_MS);
      if (recent.length) this.pairRateMap.set(ip, recent);
      else this.pairRateMap.delete(ip);
    }
  }

  checkPairRateLimit(ip) {
    const now = Date.now();
    const key = String(ip || "unknown").slice(0, 64);
    const recent = (this.pairRateMap.get(key) || []).filter((ts) => now - ts < PAIR_RATE_WINDOW_MS);
    if (recent.length >= PAIR_RATE_LIMIT) {
      this.pairRateMap.set(key, recent);
      return false;
    }
    recent.push(now);
    this.pairRateMap.set(key, recent);
    return true;
  }

  destroyRoom(rid, reason = "window_closed") {
    const r = this.rooms.get(rid);
    if (!r) return;
    this.rooms.delete(rid);
    this.pinToRoom.delete(r.pin);
    this.secretToRoom.delete(r.secretHash);
    if (r.pollWaiter) {
      const w = r.pollWaiter;
      r.pollWaiter = null;
      w({ ok: false, error: "room_closed" });
    }
    const errMsg =
      reason === "idle_ttl"
        ? "Classroom limb heartbeat timed out (300s without poll — check tunnel or whether classroom limb exited)"
        : "Classroom disconnected (window closed)";
    for (const [, waiter] of r.inflight) waiter.reject(new Error(errMsg));
    r.inflight.clear();
  }

  rotatePin(r, note) {
    this.pinToRoom.delete(r.pin);
    const np = genPin(this.pinToRoom);
    r.pin = np;
    r.strikes = 0;
    r.pinNote = note;
    this.pinToRoom.set(np, r.roomId);
    if (r.pollWaiter) {
      const w = r.pollWaiter;
      r.pollWaiter = null;
      w(this.drainPoll(r));
    }
  }

  drainPoll(r) {
    const note = r.pinNote;
    r.pinNote = "";
    const tasks = r.queue.splice(0, r.queue.length);
    return {
      ok: true,
      pin: r.pin,
      pin_formatted: `${r.pin.slice(0, 3)}-${r.pin.slice(3)}`,
      pin_note: note,
      tasks
    };
  }

  verifyAndConsumePin(rawPin) {
    const pin = String(rawPin || "").replace(/\D/g, "");
    if (pin.length !== 6) {
      return { ok: false, status: 403, error: "Invalid 6-digit PIN format." };
    }
    let matchedRoom = null;
    for (const r of this.rooms.values()) {
      if (timingSafeEqualStr(r.pin, pin)) {
        matchedRoom = r;
      }
    }
    if (!matchedRoom) {
      for (const r of this.rooms.values()) {
        r.strikes += 1;
        if (r.strikes >= MAX_PIN_STRIKES) {
          this.rotatePin(r, "5 failed attempts — auto-rotated");
        }
      }
      return { ok: false, status: 403, error: "Invalid or expired 6-digit PIN." };
    }
    this.rotatePin(matchedRoom, "Paired new AI client — rotated PIN");
    return { ok: true, room: matchedRoom };
  }

  async mintTokenForRoom(roomId) {
    const at = "cp_at_" + randHex(24);
    const expiresIn = 43200;
    this.tokens.set(await sha256Hex(at), {
      roomId,
      exp: Date.now() + expiresIn * 1000,
      raw: at
    });
    return { access_token: at, expires_in: expiresIn };
  }

  async authenticateToken(rawTok) {
    if (!rawTok) return null;
    const trec = this.tokens.get(await sha256Hex(rawTok));
    if (!trec || (trec.exp && trec.exp < Date.now())) return null;
    const room = this.rooms.get(trec.roomId);
    if (!room) return null;
    return { room, rawTok };
  }

  dispatchToLimb(room, op, payload, timeoutMs = 125000) {
    const taskId = "tk_" + randHex(6);
    const prom = new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        if (room.inflight.has(taskId)) {
          room.inflight.delete(taskId);
          reject(new Error("Classroom response timeout"));
        }
      }, timeoutMs);
      room.inflight.set(taskId, {
        resolve: (val) => {
          clearTimeout(timer);
          resolve(val);
        },
        reject: (err) => {
          clearTimeout(timer);
          reject(err);
        }
      });
    });
    room.queue.push({ task_id: taskId, op, payload });
    if (room.pollWaiter) {
      const w = room.pollWaiter;
      room.pollWaiter = null;
      w(this.drainPoll(room));
    }
    return prom;
  }

  async handleFileHttp(request, url, path) {
    const rest = path.slice("/files/".length);
    const slashIdx = rest.indexOf("/");
    const rawTokPart = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
    const rawSubPart = slashIdx === -1 ? "" : rest.slice(slashIdx + 1);
    const tok = decodeURIComponent(rawTokPart);
    const subpath = rawSubPart ? decodeURIComponent(rawSubPart) : "";

    let targetPath = (url.searchParams.get("path") || "").trim() || subpath;
    const b64Hdr = (request.headers.get("X-Target-Path-B64") || "").trim();
    if (b64Hdr) {
      try {
        targetPath = decodeBase64Utf8(b64Hdr);
      } catch {
        return jsonResp(400, { ok: false, error: "Invalid X-Target-Path-B64 header" });
      }
    }

    const auth = await this.authenticateToken(tok);
    if (!auth) {
      return jsonResp(401, { ok: false, error: "Unauthorized file token" });
    }
    if (!targetPath) {
      return jsonResp(400, { ok: false, error: "Missing ?path= or /files/<token>/<path>" });
    }

    try {
      if (request.method === "GET") {
        const res = await this.dispatchToLimb(auth.room, "file_read", { path: targetPath }, 60000);
        if (!res || !res.ok) {
          return jsonResp(404, res || { ok: false, error: "File not found" });
        }
        const rawBytes = base64ToBytes(res.data_b64 || "");
        const digest = await sha256Hex(rawBytes);
        return new Response(rawBytes, {
          status: 200,
          headers: {
            "Content-Type": "application/octet-stream",
            "Content-Disposition": buildContentDisposition(targetPath),
            "X-SHA256": digest,
            ...corsHeaders()
          }
        });
      }

      if (request.method === "PUT") {
        const rawBytes = new Uint8Array(await request.arrayBuffer());
        if (rawBytes.byteLength > MAX_FILE_BYTES) {
          return jsonResp(413, { ok: false, error: `File exceeds Worker limit (${MAX_FILE_BYTES} bytes)` });
        }
        const b64Data = bytesToBase64(rawBytes);
        const res = await this.dispatchToLimb(
          auth.room,
          "file_write",
          { path: targetPath, data_b64: b64Data },
          60000
        );
        return jsonResp(res && res.ok ? 200 : 400, res || { ok: false, error: "file_write failed" });
      }

      if (request.method === "DELETE") {
        const res = await this.dispatchToLimb(auth.room, "file_delete", { path: targetPath }, 30000);
        return jsonResp(res && res.ok ? 200 : 400, res || { ok: false, error: "file_delete failed" });
      }

      return jsonResp(405, { ok: false, error: "Method not allowed" }, { Allow: "GET, PUT, DELETE, OPTIONS" });
    } catch (err) {
      return jsonResp(500, { ok: false, error: String(err && err.message ? err.message : err) });
    }
  }

  async fetch(request) {
    this.gc();
    const url = new URL(request.url);
    const path = url.pathname;
    const base = `${url.protocol}//${url.host}`;
    const clientIp = request.headers.get("CF-Connecting-IP") || "unknown";

    if (request.method === "OPTIONS") return new Response(null, { status: 204, headers: corsHeaders() });
    if (path === "/health") {
      return jsonResp(200, { ok: true, service: SERVER_INFO.name, version: SERVER_INFO.version, activeRooms: this.rooms.size });
    }

    if (path === "/go" && request.method === "GET") {
      const psCode = LIMB_PS1_TEMPLATE.replaceAll("__DEFAULT_HUB_URL__", base).replace(/\r\n/g, "\n").replace(/\n/g, "\r\n");
      return new Response(psCode, {
        status: 200,
        headers: { "Content-Type": "text/plain; charset=us-ascii", "Cache-Control": "no-store" }
      });
    }

    if (path === "/go.py" && request.method === "GET") {
      const pyCode = LIMB_PY_TEMPLATE.replaceAll("__DEFAULT_HUB_URL__", base);
      return new Response(pyCode, {
        status: 200,
        headers: { "Content-Type": "text/x-python; charset=utf-8", "Cache-Control": "no-store" }
      });
    }

    if (path === "/.well-known/oauth-protected-resource" || path.startsWith("/.well-known/oauth-protected-resource/")) {
      return jsonResp(200, {
        resource: `${base}/mcp`,
        authorization_servers: [base],
        bearer_methods_supported: ["header"],
        scopes_supported: ["mcp"]
      });
    }
    if (path === "/.well-known/oauth-authorization-server" || path === "/.well-known/openid-configuration") {
      return jsonResp(200, {
        issuer: base,
        authorization_endpoint: `${base}/oauth/authorize`,
        token_endpoint: `${base}/oauth/token`,
        registration_endpoint: `${base}/oauth/register`,
        response_types_supported: ["code"],
        grant_types_supported: ["authorization_code", "refresh_token"],
        token_endpoint_auth_methods_supported: ["none", "client_secret_post", "client_secret_basic"],
        code_challenge_methods_supported: ["S256", "plain"],
        scopes_supported: ["mcp"]
      });
    }

    if (path.startsWith("/files/")) {
      return this.handleFileHttp(request, url, path);
    }

    if (path === "/limb/register" && request.method === "POST") {
      if (this.rooms.size >= MAX_ACTIVE_ROOMS) {
        return jsonResp(429, { ok: false, error: `Active classroom room cap reached (${MAX_ACTIVE_ROOMS}).` });
      }
      const body = await request.json().catch(() => ({}));
      const roomId = "rm_" + randHex(8);
      const secret = "ls_" + randHex(24);
      const secretHash = await sha256Hex(secret);
      const pin = genPin(this.pinToRoom);
      const room = {
        roomId,
        pin,
        pinNote: "",
        strikes: 0,
        secretHash,
        hostname: String(body.hostname || "Classroom-PC").slice(0, 64),
        osInfo: String(body.os_info || "Windows").slice(0, 64),
        defaultCwd: String(body.default_cwd || "D:\\").slice(0, 260),
        lastSeen: Date.now(),
        queue: [],
        inflight: new Map(),
        pollWaiter: null
      };
      this.rooms.set(roomId, room);
      this.pinToRoom.set(pin, roomId);
      this.secretToRoom.set(secretHash, roomId);
      return jsonResp(200, {
        ok: true,
        room_id: roomId,
        limb_secret: secret,
        pin,
        pin_formatted: `${pin.slice(0, 3)}-${pin.slice(3)}`,
        mcp_endpoint: `${base}/mcp`
      });
    }

    if (path === "/limb/poll" && request.method === "POST") {
      const sh = await sha256Hex(request.headers.get("X-Limb-Secret") || "");
      const rid = this.secretToRoom.get(sh);
      const r = rid ? this.rooms.get(rid) : null;
      if (!r) return jsonResp(404, { ok: false, error: "room_not_found" });
      r.lastSeen = Date.now();
      if (r.queue.length > 0 || r.pinNote) return jsonResp(200, this.drainPoll(r));
      if (r.pollWaiter) {
        const prev = r.pollWaiter;
        r.pollWaiter = null;
        prev(this.drainPoll(r));
      }
      const payload = await new Promise((resolve) => {
        r.pollWaiter = resolve;
        setTimeout(() => {
          if (r.pollWaiter === resolve) {
            r.pollWaiter = null;
            resolve(this.drainPoll(r));
          }
        }, 22000);
      });
      return jsonResp(payload.ok ? 200 : 404, payload);
    }

    if (path === "/limb/reply" && request.method === "POST") {
      const sh = await sha256Hex(request.headers.get("X-Limb-Secret") || "");
      const rid = this.secretToRoom.get(sh);
      const r = rid ? this.rooms.get(rid) : null;
      if (!r) return jsonResp(404, { ok: false });
      r.lastSeen = Date.now();
      const body = await request.json().catch(() => null);
      if (!body || typeof body !== "object") return jsonResp(400, { ok: false, error: "Invalid JSON" });
      const w = r.inflight.get(body.task_id);
      if (w) {
        r.inflight.delete(body.task_id);
        w.resolve(body.result || {});
      }
      return jsonResp(200, { ok: true });
    }

    if (path === "/limb/disconnect" && request.method === "POST") {
      const sh = await sha256Hex(request.headers.get("X-Limb-Secret") || "");
      const rid = this.secretToRoom.get(sh);
      if (rid) this.destroyRoom(rid, "window_closed");
      return jsonResp(200, { ok: Boolean(rid) });
    }

    if (path === "/pair" && request.method === "POST") {
      if (!this.checkPairRateLimit(clientIp)) {
        return jsonResp(429, { ok: false, error: "Too many pairing attempts; retry in 60s." });
      }
      const body = await request.json().catch(() => null);
      if (!body || typeof body !== "object") {
        return jsonResp(400, { ok: false, error: "Invalid JSON" });
      }
      const requiredKey = String(this.env.PORTAL_ACCESS_KEY || "").trim();
      if (requiredKey) {
        const providedKey = String(request.headers.get("X-Portal-Key") || body.access_key || "").trim();
        if (!timingSafeEqualStr(providedKey, requiredKey)) {
          return jsonResp(401, { ok: false, error: "Invalid or missing X-Portal-Key." });
        }
      }
      const check = this.verifyAndConsumePin(body.pin);
      if (!check.ok) {
        return jsonResp(check.status, { ok: false, error: check.error });
      }
      const toks = await this.mintTokenForRoom(check.room.roomId);
      const at = toks.access_token;
      return jsonResp(200, {
        ok: true,
        mcp_url: `${base}/mcp`,
        one_paste_mcp_url: `${base}/mcp/${at}`,
        bearer_token: at,
        files_base_url: `${base}/files/${at}`,
        expires_in: toks.expires_in
      });
    }

    if (path === "/oauth/register" && request.method === "POST") {
      const meta = await request.json().catch(() => ({}));
      const cid = "mcp_" + randHex(12);
      const authMethod = meta.token_endpoint_auth_method || "none";
      const secret = authMethod === "none" ? "" : randHex(24);
      this.clients.set(cid, {
        secretHash: secret ? await sha256Hex(secret) : "",
        redirectUris: meta.redirect_uris || [],
        authMethod
      });
      const out = {
        client_id: cid,
        redirect_uris: meta.redirect_uris || [],
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        token_endpoint_auth_method: authMethod
      };
      if (secret) out.client_secret = secret;
      return jsonResp(201, out);
    }

    if (path === "/oauth/authorize" && request.method === "GET") {
      const q = url.searchParams;
      const html = `<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>6位配对码授权</title><body style="background:#131314;color:#fff;font-family:system-ui;display:flex;justify-content:center;align-items:center;min-height:100vh;margin:0"><form method="POST" action="/oauth/authorize" style="background:#1e1f20;padding:24px;border-radius:16px;max-width:360px;width:90%"><h3>输入机房屏幕 6 位配对码</h3><input type="hidden" name="client_id" value="${escapeHtml(q.get("client_id"))}"><input type="hidden" name="redirect_uri" value="${escapeHtml(q.get("redirect_uri"))}"><input type="hidden" name="state" value="${escapeHtml(q.get("state"))}"><input type="hidden" name="code_challenge" value="${escapeHtml(q.get("code_challenge"))}"><input type="hidden" name="code_challenge_method" value="${escapeHtml(q.get("code_challenge_method") || "S256")}"><input name="pin" maxlength="7" placeholder="000-000" autofocus required style="width:100%;box-sizing:border-box;font-size:24px;text-align:center;letter-spacing:5px;padding:10px;border-radius:10px;background:#131314;color:#fff;border:1px solid #555"><button style="width:100%;margin-top:14px;padding:12px;border-radius:10px;border:0;background:#a8c7fa;color:#062e6f;font-weight:700">验证并连接</button></form></body>`;
      return new Response(html, { status: 200, headers: { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" } });
    }

    if (path === "/oauth/authorize" && request.method === "POST") {
      if (!this.checkPairRateLimit(clientIp)) {
        return new Response("Too many pairing attempts; retry in 60s.", { status: 429 });
      }
      const fd = await request.formData();
      const check = this.verifyAndConsumePin(fd.get("pin"));
      if (!check.ok) {
        return new Response(check.error, { status: check.status });
      }
      const code = "ac_" + randHex(20);
      this.codes.set(code, {
        roomId: check.room.roomId,
        clientId: String(fd.get("client_id") || ""),
        redirectUri: String(fd.get("redirect_uri") || ""),
        challenge: String(fd.get("code_challenge") || ""),
        method: String(fd.get("code_challenge_method") || "S256"),
        exp: Date.now() + 180000
      });
      const target = new URL(String(fd.get("redirect_uri")));
      target.searchParams.set("code", code);
      if (fd.get("state")) target.searchParams.set("state", String(fd.get("state")));
      target.searchParams.set("iss", base);
      return Response.redirect(target.toString(), 302);
    }

    if (path === "/oauth/token" && request.method === "POST") {
      const txt = await request.text();
      const p = new URLSearchParams(txt);
      const code = p.get("code") || "";
      const crec = this.codes.get(code);
      this.codes.delete(code);
      if (!crec || crec.exp < Date.now() || !this.rooms.has(crec.roomId)) return jsonResp(401, { error: "invalid_grant" });
      if (crec.challenge) {
        const v = p.get("code_verifier") || "";
        const calc = crec.method === "plain" ? v : await sha256Base64Url(v);
        if (!timingSafeEqualStr(calc, crec.challenge)) return jsonResp(401, { error: "invalid_grant" });
      }
      const toks = await this.mintTokenForRoom(crec.roomId);
      return jsonResp(200, {
        access_token: toks.access_token,
        token_type: "Bearer",
        expires_in: toks.expires_in,
        scope: "mcp"
      });
    }

    if (path === "/mcp" || path.startsWith("/mcp/")) {
      if (request.method === "GET") {
        return jsonResp(405, { error: "Stateless Streamable HTTP MCP: send JSON-RPC via POST." }, { Allow: "POST, OPTIONS" });
      }
      if (request.method === "DELETE") {
        return new Response("", { status: 204, headers: corsHeaders() });
      }
      if (request.method !== "POST") {
        return jsonResp(405, { error: "Method not allowed" }, { Allow: "POST, OPTIONS" });
      }
      const authHdr = request.headers.get("Authorization") || "";
      const rawTok = authHdr.startsWith("Bearer ") ? authHdr.slice(7).trim() : path.startsWith("/mcp/") ? path.slice(5) : "";
      const auth = await this.authenticateToken(rawTok);
      if (!auth) {
        return jsonResp(
          401,
          { error: "unauthorized" },
          { "WWW-Authenticate": `Bearer resource_metadata="${base}/.well-known/oauth-protected-resource"` }
        );
      }
      const rpc = await request.json().catch(() => null);
      if (!rpc || typeof rpc !== "object") {
        return jsonResp(400, { jsonrpc: "2.0", id: null, error: { code: -32700, message: "Parse error" } });
      }
      if (String(rpc.method || "").startsWith("notifications/")) return new Response("", { status: 202, headers: corsHeaders() });
      if (rpc.method === "initialize") {
        return jsonResp(200, {
          jsonrpc: "2.0",
          id: rpc.id,
          result: {
            protocolVersion: "2025-03-26",
            capabilities: { tools: { listChanged: false } },
            serverInfo: SERVER_INFO
          }
        });
      }
      if (rpc.method === "tools/list") {
        return jsonResp(200, { jsonrpc: "2.0", id: rpc.id, result: { tools: PORTAL_TOOLS } });
      }
      if (rpc.method === "tools/call") {
        const tname = rpc.params?.name;
        const targs = rpc.params?.arguments || {};
        if (tname === "file_transfer_info") {
          const filesBase = `${base}/files/${auth.rawTok}`;
          const info = {
            files_base_url: filesBase,
            max_file_bytes: MAX_FILE_BYTES,
            examples: {
              download: `curl -fsSL "${filesBase}/?path=D:/work/screen.png" -o /tmp/screen.png`,
              upload: `curl -fsSL -X PUT "${filesBase}/?path=D:/work/app.py" --data-binary @/tmp/app.py`,
              delete: `curl -fsSL -X DELETE "${filesBase}/?path=D:/work/tmp.txt"`
            }
          };
          return jsonResp(200, {
            jsonrpc: "2.0",
            id: rpc.id,
            result: { content: [{ type: "text", text: JSON.stringify(info, null, 2) }], isError: false }
          });
        }
        const reqTimeoutSec = Number(targs.timeout_sec || 120);
        const timeoutMs = Math.min(Math.max(Number.isFinite(reqTimeoutSec) ? reqTimeoutSec : 120, 1), 600) * 1000 + 5000;
        try {
          const res = await this.dispatchToLimb(auth.room, tname, targs, timeoutMs);
          return jsonResp(200, {
            jsonrpc: "2.0",
            id: rpc.id,
            result: { content: [{ type: "text", text: JSON.stringify(res, null, 2) }], isError: !res || !res.ok }
          });
        } catch (err) {
          return jsonResp(200, {
            jsonrpc: "2.0",
            id: rpc.id,
            result: { content: [{ type: "text", text: JSON.stringify({ ok: false, error: String(err && err.message ? err.message : err) }) }], isError: true }
          });
        }
      }
      return jsonResp(200, {
        jsonrpc: "2.0",
        id: rpc.id,
        error: { code: -32601, message: `Method not found: ${rpc.method}` }
      });
    }

    return jsonResp(404, { error: "Not found" });
  }
}

export default {
  async fetch(request, env) {
    const id = env.PORTAL_HUB.idFromName("global-classroom-hub");
    return env.PORTAL_HUB.get(id).fetch(request);
  }
};
