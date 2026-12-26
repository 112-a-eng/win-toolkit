<#
.SYNOPSIS
    远程 CMD —— 在另一台装了本工具包的电脑上执行命令行
.DESCRIPTION
    两台电脑都运行本工具即可互相操作，走一条最简 TCP 协议：

        server 端：监听一个端口，等别人连进来执行命令
        client 端：连到对方的监听端口，把命令发过去，把输出拿回来

    协议（每行一条，UTF-8，内容用 base64 避免编码/换行问题）：
        S -> C:  TOOLKIT-RCMD/1.0
        C -> S:  AUTH <base64(口令)>
        S -> C:  OK | DENY
        C -> S:  RUN <base64(命令)>
        S -> C:  OUT <base64(输出)>  然后  RC <退出码>
        C -> S:  QUIT   ->   S -> C: BYE

    安全设计（重要）：
      * 服务端必须有口令，空口令会自动生成一个随机口令并打印出来
      * 不会自启动、不会驻留、不写注册表 —— 只在你点「运行」期间才监听
      * 所有收到的命令都会打印在界面上，谁连过、执行了什么一目了然
      * 默认只在局域网用；不要把端口映射到公网
.PARAMETER Mode
    server：监听等待连接；client：连接到远端执行命令。默认 server。
.PARAMETER Listen
    server 模式的监听地址，默认 0.0.0.0（所有网卡）。
    只想本机调试就填 127.0.0.1。
.PARAMETER Port
    TCP 端口，默认 4444，两端要一致。
.PARAMETER Password
    口令。留空则自动生成一个随机口令并打印出来。
.PARAMETER Target
    client 模式的远端地址（IP 或主机名）。
.PARAMETER Command
    client 模式要发送的命令；多条用换行分隔。留空进入交互模式（敲一行执行一行）。
.PARAMETER TimeoutMs
    单条命令的最长时间（毫秒），默认 20000，超时会杀掉子进程。
.PARAMETER MaxSessions
    server 模式最多服务多少个连接后自动退出，0 = 一直听（默认 0）。
.PARAMETER SelfTest
    不开网络跑一遍自检（含本机回环的完整收发），用于回归测试。
.EXAMPLE
    .\14-远程CMD.ps1 -Mode server -Port 4444
.EXAMPLE
    .\14-远程CMD.ps1 -Mode client -Target 192.168.1.20 -Port 4444 -Password abcd1234 -Command ipconfig
.EXAMPLE
    .\14-远程CMD.ps1 -SelfTest
#>
[CmdletBinding()]
param(
    [ValidateSet('server', 'client')]
    [string]$Mode = 'server',
    [string]$Listen = '0.0.0.0',
    [int]$Port = 4444,
    [string]$Password = '',
    [string]$Target = '',
    [string]$Command = '',
    [int]$TimeoutMs = 20000,
    [int]$MaxSessions = 0,
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

$script:Utf8 = New-Object System.Text.UTF8Encoding($false)
# cmd.exe 的输出用的是系统 OEM 代码页（中文 Windows 是 936/GBK）。
# 试过在命令前加 `chcp 65001 &` 强制 UTF-8，但 echo 这类内部命令仍按原代码页输出，
# 所以老老实实按 OEM 代码页解码，中文才不会乱。
$script:CmdEncoding = $null
try {
    $oem = [System.Globalization.CultureInfo]::CurrentCulture.TextInfo.OEMCodePage
    try {
        $script:CmdEncoding = [System.Text.Encoding]::GetEncoding($oem)
    } catch {
        # PowerShell 7 (.NET Core) 默认不带 GBK 等代码页，要显式注册一次
        try {
            [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance)
            $script:CmdEncoding = [System.Text.Encoding]::GetEncoding($oem)
        } catch { $script:CmdEncoding = $null }
    }
} catch { }
if (-not $script:CmdEncoding) { $script:CmdEncoding = [System.Text.Encoding]::Default }
$script:MaxOutput = 60000          # 单条命令回传的最大字符数

function Write-Step([string]$Text) {
    Write-Host ''
    Write-Host ('  ' + $Text) -ForegroundColor DarkCyan
}
function Write-Ok([string]$Text)   { Write-Host ('  ' + $Text) -ForegroundColor Green }
function Write-Warn2([string]$Text) { Write-Host ('  ' + $Text) -ForegroundColor Yellow }
function Write-Bad([string]$Text)  { Write-Host ('  ' + $Text) -ForegroundColor Red }

# ---------------------------------------------------------------- 编码小工具
function ConvertTo-B64([string]$Text) {
    return [Convert]::ToBase64String($script:Utf8.GetBytes($Text))
}
function ConvertFrom-B64([string]$B64) {
    try { return $script:Utf8.GetString([Convert]::FromBase64String($B64)) }
    catch { return '' }
}

function Limit-Output([string]$Text) {
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $script:MaxOutput) { return $Text }
    return ($Text.Substring(0, $script:MaxOutput) +
            "`r`n...[输出过大，已截断，原长 " + $Text.Length + " 字符]")
}

# ---------------------------------------------------------------- 执行一条命令
function Invoke-RemoteCommand {
    param([string]$CommandLine, [string]$WorkDir, [int]$TimeoutMs)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = Join-Path $env:SystemRoot 'System32\cmd.exe'
    $psi.Arguments = '/c ' + $CommandLine
    $psi.WorkingDirectory = $WorkDir
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.StandardOutputEncoding = $script:CmdEncoding
    $psi.StandardErrorEncoding = $script:CmdEncoding

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
    } catch {
        return @{ Output = ('启动失败: ' + $_.Exception.Message); ExitCode = -1 }
    }

    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    try { $proc.StandardInput.Close() } catch { }

    $exited = $proc.WaitForExit($TimeoutMs)
    if (-not $exited) {
        try { $proc.Kill() } catch { }
        $o = ''; $e = ''
        try { $o = $outTask.Result } catch { }
        try { $e = $errTask.Result } catch { }
        return @{ Output = ($o + $e + "`r`n[超时 ${TimeoutMs}ms，已终止]"); ExitCode = -1 }
    }
    $o = ''; $e = ''
    try { $o = $outTask.Result } catch { }
    try { $e = $errTask.Result } catch { }
    $text = [string]$o
    if ($e) { $text = $text + $e }
    return @{ Output = $text; ExitCode = $proc.ExitCode }
}

# ---------------------------------------------------------------- 服务端：处理一个连接
function Invoke-RcmSession {
    param($Client, [string]$Password, [int]$TimeoutMs)

    $peer = 'unknown'
    try { $peer = $Client.Client.RemoteEndPoint.ToString() } catch { }
    Write-Host ('  [连接] {0}  {1}' -f $peer, (Get-Date -Format 'HH:mm:ss')) -ForegroundColor Cyan

    $stream = $Client.GetStream()
    $stream.ReadTimeout  = $TimeoutMs
    $stream.WriteTimeout = $TimeoutMs
    $reader = New-Object System.IO.StreamReader($stream, $script:Utf8)
    $writer = New-Object System.IO.StreamWriter($stream, $script:Utf8)
    $writer.AutoFlush = $true

    try {
        $writer.WriteLine('TOOLKIT-RCMD/1.0')

        # ---- 认证 ----
        $line = $reader.ReadLine()
        $ok = $false
        if ($line -and $line.StartsWith('AUTH ')) {
            $given = $line.Substring(5).Trim()
            if ($given -eq (ConvertTo-B64 $Password)) { $ok = $true }
        }
        if (-not $ok) {
            $writer.WriteLine('DENY')
            Write-Bad ('[拒绝] {0} 口令错误' -f $peer)
            return
        }
        $writer.WriteLine('OK')
        Write-Ok ('[通过] {0} 口令验证成功' -f $peer)

        $workDir = [System.IO.Path]::GetPathRoot($env:SystemRoot)
        if (-not $workDir) { $workDir = $env:SystemDrive + '\' }

        # ---- 命令循环 ----
        while ($true) {
            $line = $reader.ReadLine()
            if ($null -eq $line) { break }
            if ($line -eq 'QUIT') { $writer.WriteLine('BYE'); break }
            if (-not $line.StartsWith('RUN ')) {
                $writer.WriteLine('ERR unknown-command')
                continue
            }

            $cmd = ConvertFrom-B64 ($line.Substring(4).Trim())
            if (-not $cmd) { continue }

            # cd 单独处理：保持会话的工作目录
            $m = [regex]::Match($cmd, '^\s*(cd|chdir)\s*(.*)$', 'IgnoreCase')
            if ($m.Success) {
                $arg = $m.Groups[2].Value.Trim().Trim('"')
                if (-not $arg) {
                    $text = $workDir; $code = 0
                } else {
                    $new = $arg
                    if (-not [System.IO.Path]::IsPathRooted($new)) {
                        try { $new = Join-Path $workDir $new } catch { }
                    }
                    if (Test-Path -LiteralPath $new -PathType Container) {
                        try {
                            $workDir = (Resolve-Path -LiteralPath $new).Path
                            $text = $workDir; $code = 0
                        } catch { $text = ('切换失败: ' + $_.Exception.Message); $code = 1 }
                    } else {
                        $text = ('目录不存在: ' + $new); $code = 1
                    }
                }
            } else {
                $r = Invoke-RemoteCommand -CommandLine $cmd -WorkDir $workDir -TimeoutMs $TimeoutMs
                $text = Limit-Output $r.Output
                $code = [int]$r.ExitCode
            }

            $writer.WriteLine('OUT ' + (ConvertTo-B64 $text))
            $writer.WriteLine('RC ' + [string]$code)

            # 本地也留一份痕迹：谁在什么时候执行了什么
            Write-Host ('  [{0}] {1}' -f $peer, $cmd) -ForegroundColor DarkGray
            $preview = @(($text -split "`r?`n") | Where-Object { $_ -and $_.Trim() } | Select-Object -First 2)
            if ($preview.Count -gt 0) {
                Write-Host ('      -> ' + ($preview -join ' | ')) -ForegroundColor DarkGray
            } else {
                Write-Host ('      -> (无输出) rc=' + $code) -ForegroundColor DarkGray
            }
        }
    } catch {
        Write-Warn2 ('[断开] {0}: {1}' -f $peer, $_.Exception.Message)
    } finally {
        try { $writer.Close() } catch { }
        try { $reader.Close() } catch { }
        try { $Client.Close() } catch { }
    }
}

function Start-RcmServer {
    param([string]$Listen, [int]$Port, [string]$Password, [int]$TimeoutMs, [int]$MaxSessions)

    $addr = [System.Net.IPAddress]::Any
    if ($Listen -and $Listen -ne '0.0.0.0' -and $Listen -ne '*') {
        $addr = [System.Net.IPAddress]::Parse($Listen)
    }

    $listener = New-Object System.Net.Sockets.TcpListener($addr, $Port)
    try {
        $listener.Start()
    } catch {
        Write-Bad ('无法监听 {0}:{1} —— {2}' -f $Listen, $Port, $_.Exception.Message)
        Write-Warn2 '端口可能被占用，或需要管理员权限。换个端口试试。'
        return
    }

    try {
        $sessions = 0
        while ($true) {
            $client = $listener.AcceptTcpClient()
            $sessions++
            Invoke-RcmSession -Client $client -Password $Password -TimeoutMs $TimeoutMs
            if ($MaxSessions -gt 0 -and $sessions -ge $MaxSessions) { break }
        }
    } finally {
        try { $listener.Stop() } catch { }
        Write-Host '  监听已停止' -ForegroundColor DarkGray
    }
}

# ---------------------------------------------------------------- 客户端
function Connect-Rcm {
    param([string]$Target, [int]$Port, [string]$Password, [int]$TimeoutMs)

    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $iar = $client.BeginConnect($Target, $Port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            try { $client.Close() } catch { }
            return @{ Ok = $false; Error = ('连接超时（{0} ms）' -f $TimeoutMs) }
        }
        $client.EndConnect($iar)
    } catch {
        try { $client.Close() } catch { }
        return @{ Ok = $false; Error = ('连接失败: ' + $_.Exception.Message) }
    }

    $stream = $client.GetStream()
    $stream.ReadTimeout  = $TimeoutMs
    $stream.WriteTimeout = $TimeoutMs
    $reader = New-Object System.IO.StreamReader($stream, $script:Utf8)
    $writer = New-Object System.IO.StreamWriter($stream, $script:Utf8)
    $writer.AutoFlush = $true

    try {
        $banner = $reader.ReadLine()          # TOOLKIT-RCMD/1.0
        $writer.WriteLine('AUTH ' + (ConvertTo-B64 $Password))
        $resp = $reader.ReadLine()
    } catch {
        try { $client.Close() } catch { }
        return @{ Ok = $false; Error = ('握手失败: ' + $_.Exception.Message) }
    }
    if ($resp -ne 'OK') {
        try { $client.Close() } catch { }
        return @{ Ok = $false; Error = '口令错误（服务端拒绝了连接）' }
    }
    return @{
        Ok = $true; Client = $client; Reader = $reader; Writer = $writer;
        Banner = $banner; Error = ''
    }
}

function Invoke-RcmRemote {
    param($Session, [string]$CommandText, [int]$TimeoutMs)

    try {
        $Session.Writer.WriteLine('RUN ' + (ConvertTo-B64 $CommandText))
        $line = $Session.Reader.ReadLine()
        if ($null -eq $line) { return @{ Ok = $false; Output = '连接已断开'; ExitCode = -1 } }
        if (-not $line.StartsWith('OUT ')) {
            return @{ Ok = $false; Output = ('协议异常: ' + $line); ExitCode = -1 }
        }
        $output = ConvertFrom-B64 ($line.Substring(4).Trim())
        $rcLine = $Session.Reader.ReadLine()
        $code = 0
        if ($rcLine -and $rcLine.StartsWith('RC ')) {
            [void][int]::TryParse($rcLine.Substring(3).Trim(), [ref]$code)
        }
        return @{ Ok = $true; Output = $output; ExitCode = $code }
    } catch {
        return @{ Ok = $false; Output = ('发送失败: ' + $_.Exception.Message); ExitCode = -1 }
    }
}

function Close-Rcm {
    param($Session)
    try { $Session.Writer.WriteLine('QUIT') } catch { }
    try { [void]$Session.Reader.ReadLine() } catch { }
    try { $Session.Writer.Close() } catch { }
    try { $Session.Reader.Close() } catch { }
    try { $Session.Client.Close() } catch { }
}

function Invoke-RcmClient {
    param([string]$Target, [int]$Port, [string]$Password, [string]$CommandText, [int]$TimeoutMs)

    if (-not $Target) {
        Write-Bad 'client 模式必须填「远端地址」（-Target）'
        return
    }

    Write-Step ('连接 {0}:{1} ...' -f $Target, $Port)
    $s = Connect-Rcm -Target $Target -Port $Port -Password $Password -TimeoutMs $TimeoutMs
    if (-not $s.Ok) {
        Write-Bad $s.Error
        Write-Warn2 '确认对方已经点了「运行」开启监听，且端口、口令一致。'
        return
    }
    Write-Ok ('已连接（协议 {0}），口令验证通过' -f $s.Banner)

    $lines = @()
    if ($CommandText) {
        $lines = @($CommandText -split "`r?`n" | Where-Object { $_.Trim() })
    }

    if ($lines.Count -eq 0) {
        # 交互模式
        Write-Host ''
        Write-Host '  输入命令后回车执行；输入 exit 或 quit 断开。' -ForegroundColor DarkGray
        while ($true) {
            Write-Host ''
            Write-Host '  remote> ' -NoNewline -ForegroundColor Yellow
            $typed = ''
            try { $typed = Read-Host } catch { break }
            if ($null -eq $typed) { break }
            $typed = $typed.Trim()
            if (-not $typed) { continue }
            if ($typed -in @('exit', 'quit')) { break }
            $r = Invoke-RcmRemote -Session $s -CommandText $typed -TimeoutMs $TimeoutMs
            if (-not $r.Ok) { Write-Bad $r.Output; break }
            if ($r.Output -and $r.Output.Trim()) {
                Write-Host $r.Output.TrimEnd()
            } else {
                Write-Host ('  (无输出) 退出码 ' + $r.ExitCode) -ForegroundColor DarkGray
            }
            if ($r.ExitCode -ne 0) {
                Write-Host ('  [退出码 ' + $r.ExitCode + ']') -ForegroundColor DarkYellow
            }
        }
    } else {
        foreach ($cmd in $lines) {
            Write-Host ''
            Write-Host ('  > ' + $cmd) -ForegroundColor Yellow
            $r = Invoke-RcmRemote -Session $s -CommandText $cmd -TimeoutMs $TimeoutMs
            if (-not $r.Ok) { Write-Bad $r.Output; break }
            if ($r.Output -and $r.Output.Trim()) {
                Write-Host $r.Output.TrimEnd()
            } else {
                Write-Host '  (无输出)' -ForegroundColor DarkGray
            }
            if ($r.ExitCode -ne 0) {
                Write-Host ('  [退出码 ' + $r.ExitCode + ']') -ForegroundColor DarkYellow
            }
        }
    }

    Close-Rcm -Session $s
    Write-Step '已断开'
}

# ---------------------------------------------------------------- 自检
function Invoke-RcmSelfTest {
    $script:Failures = 0
    function Check([string]$Name, [bool]$Cond, [string]$Detail) {
        if ($Cond) { Write-Host ('  [通过] ' + $Name) -ForegroundColor Green }
        else {
            Write-Host ('  [失败] ' + $Name + '  ' + $Detail) -ForegroundColor Red
            $script:Failures++
        }
    }

    Write-Host '远程 CMD 自检' -ForegroundColor Cyan
    Write-Host '--------------------------------'

    # 1) base64 往返（含中文）
    $sample = '你好 hello 123 !@#'
    Check 'base64 往返（含中文）' ((ConvertFrom-B64 (ConvertTo-B64 $sample)) -eq $sample) ''

    # 2) 本地执行命令
    $root = [System.IO.Path]::GetPathRoot($env:SystemRoot)
    $r = Invoke-RemoteCommand -CommandLine 'echo selftest-ok' -WorkDir $root -TimeoutMs 15000
    Check '执行 echo 拿到输出' ($r.Output -match 'selftest-ok') ('输出=' + $r.Output)
    Check '退出码为 0' ($r.ExitCode -eq 0) ('rc=' + $r.ExitCode)

    # 3) 输出带中文
    $r2 = Invoke-RemoteCommand -CommandLine 'echo 中文测试' -WorkDir $root -TimeoutMs 15000
    Check '中文输出不乱码' ($r2.Output -match '中文测试') ('输出=' + $r2.Output)

    # 4) 超时要能终止
    $r3 = Invoke-RemoteCommand -CommandLine 'ping -n 30 127.0.0.1 >nul' -WorkDir $root -TimeoutMs 800
    Check '超时被终止' ($r3.Output -match '超时') ('输出=' + $r3.Output)
    Check '超时返回 -1' ($r3.ExitCode -eq -1) ('rc=' + $r3.ExitCode)

    # 5) 端到端：本机回环起服务端，用客户端连上去
    $probe = New-Object System.Net.Sockets.TcpListener([System.Net.IPAddress]::Loopback, 0)
    $probe.Start()
    $port = $probe.LocalEndpoint.Port
    $probe.Stop()

    $rs = [runspacefactory]::CreateRunspace()
    $rs.Open()
    $ps = [powershell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param($ScriptPath, $Port, $Password)
        & $ScriptPath -Mode server -Listen '127.0.0.1' -Port $Port `
            -Password $Password -MaxSessions 2 -TimeoutMs 15000
    }).AddArgument($PSCommandPath).AddArgument($port).AddArgument('selftest-pass-9f')

    $handle = $ps.BeginInvoke()
    Start-Sleep -Milliseconds 900

    # 5a) 错口令要被拒绝
    $bad = Connect-Rcm -Target '127.0.0.1' -Port $port -Password 'wrong-password' -TimeoutMs 8000
    Check '错口令被拒绝' (-not $bad.Ok) ('返回=' + $bad.Error)

    # 5b) 对口令能连上并执行命令
    $s = Connect-Rcm -Target '127.0.0.1' -Port $port -Password 'selftest-pass-9f' -TimeoutMs 8000
    if ($s.Ok) {
        $r4 = Invoke-RcmRemote -Session $s -CommandText 'echo e2e-ok' -TimeoutMs 15000
        Check '端到端执行 echo' ($r4.Output -match 'e2e-ok') ('输出=' + $r4.Output)
        Check '端到端退出码为 0' ($r4.ExitCode -eq 0) ('rc=' + $r4.ExitCode)
        $r5 = Invoke-RcmRemote -Session $s -CommandText 'cd /' -TimeoutMs 15000
        Check 'cd 切换目录' ($r5.ExitCode -eq 0) ('输出=' + $r5.Output)
        Close-Rcm -Session $s
    } else {
        Check '口令正确能连上' $false ('错误=' + $s.Error)
    }

    try { [void]$handle.AsyncWaitHandle.WaitOne(8000) } catch { }
    try { $ps.Stop() } catch { }
    try { $ps.Dispose() } catch { }
    try { $rs.Close() } catch { }

    Write-Host '--------------------------------'
    if ($script:Failures -eq 0) {
        Write-Host '  自检通过' -ForegroundColor Green
        return 0
    }
    Write-Host ('  自检失败 ' + $script:Failures + ' 项') -ForegroundColor Red
    return 1
}

# ================================================================ 入口
if ($SelfTest) { exit (Invoke-RcmSelfTest) }

if (-not $Password) {
    $Password = [guid]::NewGuid().ToString('N').Substring(0, 8)
    Write-Warn2 ('未指定口令，已自动生成：' + $Password)
}

if ($Mode -eq 'server') {
    Write-Step '远程 CMD 服务端'
    $bound = $Listen
    $localIps = @()
    try {
        $localIps = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike '127.*' } | Select-Object -ExpandProperty IPAddress)
    } catch { }
    if ($localIps.Count -eq 0) {
        try {
            $localIps = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
                Where-Object { $_.AddressFamily -eq 'InterNetwork' } |
                ForEach-Object { $_.IPAddressToString })
        } catch { }
    }
    Write-Host ('  监听地址: {0}:{1}' -f $bound, $Port) -ForegroundColor White
    if ($localIps.Count -gt 0) {
        Write-Host ('  本机地址: ' + ($localIps -join ', ')) -ForegroundColor DarkGray
    }
    Write-Host ('  口令:     {0}' -f $Password) -ForegroundColor Yellow
    Write-Host ''
    Write-Host '  对方这样连过来：' -ForegroundColor DarkGray
    Write-Host ('    .\14-远程CMD.ps1 -Mode client -Target <上面的本机地址> -Port {0} -Password {1}' -f $Port, $Password) -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  ⚠ 只在自己信任的局域网里用；不要把端口映射到公网。' -ForegroundColor Yellow
    Write-Host '  按「停止」或 Ctrl+C 结束监听。' -ForegroundColor DarkGray
    Write-Host ''
    Start-RcmServer -Listen $Listen -Port $Port -Password $Password -TimeoutMs $TimeoutMs -MaxSessions $MaxSessions
} else {
    Write-Step '远程 CMD 客户端'
    Invoke-RcmClient -Target $Target -Port $Port -Password $Password -CommandText $Command -TimeoutMs $TimeoutMs
}
