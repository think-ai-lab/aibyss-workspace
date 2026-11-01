# stop-services.ps1 と、止める判定の部品のテスト。
#
# stop-services はプロセスを本当に止めるので、実サービスと実の窓へ絶対に届かないようにする。守りは 3 重にしてある:
#   1. 流すのは stop-services.ps1 の写し。写しの既定のポートは押さえた高位ポート、窓のパターンは一致しない値へ
#      書き換えてある（差し替えの読み取りが壊れても、実ポートと実の窓へは行かない）
#   2. overrides でポートと窓のパターンを全部差し替える（足りなければスクリプトが何もせず終わる）
#   3. 子プロセスの PATH から本物の docker を外し、偽物だけが見える状態で流す
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("net", "failures", "docker", "config", "stop")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$script:DisposableChildren = [System.Collections.Generic.List[object]]::new()
$script:RealPorts = @(6379, 15021, 8100, 8101, 3200, 18080)

# 実の窓が巻き込まれていないことを最後に確かめるための控え。読むだけで、何も変えない。
$script:RealWindowsBefore = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -match '^aibyss-(c2|v2|irodori)-' } | ForEach-Object { $_.Id })

function New-StopScriptCopy {
    <#
    .SYNOPSIS
        既定のポートと窓のパターンを安全な値へ書き換えた stop-services.ps1 の写しを作る。

    .DESCRIPTION
        書き換える行が見つからなければ例外にする（書き換えないまま流さないように）。

    .OUTPUTS
        PSCustomObject（Script, WsDir）
    #>
    $wsDir = Join-Path (New-TestSandbox) "aibyss-workspace"
    $scriptsDir = Join-Path $wsDir "scripts"
    New-Item -ItemType Directory -Force -Path (Join-Path $scriptsDir "lib") | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "stop-services.ps1") -Destination $scriptsDir
    Get-ChildItem -LiteralPath (Join-Path $script:ScriptsDir "lib") -File -Filter "*.ps1" | Copy-Item -Destination (Join-Path $scriptsDir "lib")

    $configPath = Join-Path $scriptsDir "lib/config.ps1"
    $text = [System.IO.File]::ReadAllText($configPath)
    $portsPattern = '\$ports = @\{ Redis = 6379; Voicevox = 15021; C2Dev = 8101; C2Prod = 8100; V2Dev = 3200; V2Prod = 3200; Irodori = 18080 \}'
    $windowPattern = '\$windowTitlePattern = "\^aibyss-\(c2\|v2\|irodori\)-"'
    foreach ($pattern in @($portsPattern, $windowPattern)) {
        if (-not [regex]::IsMatch($text, $pattern)) {
            throw "写しの書き換えの対象が見つかりません: $pattern"
        }
    }
    $safePorts = '$ports = @{ Redis = ' + (New-ReservedTcpPort) + '; Voicevox = ' + (New-ReservedTcpPort) + '; C2Dev = ' + (New-ReservedTcpPort) + '; C2Prod = ' + (New-ReservedTcpPort) + '; V2Dev = ' + (New-ReservedTcpPort) + '; V2Prod = ' + (New-ReservedTcpPort) + '; Irodori = ' + (New-ReservedTcpPort) + ' }'
    $text = [regex]::Replace($text, $portsPattern, { param($match) $safePorts })
    $text = [regex]::Replace($text, $windowPattern, { param($match) '$windowTitlePattern = "^aibyss-no-such-window-copy$"' })
    [System.IO.File]::WriteAllText($configPath, $text, [System.Text.UTF8Encoding]::new($false))
    return [pscustomobject]@{ Script = Join-Path $scriptsDir "stop-services.ps1"; WsDir = $wsDir }
}

$script:StopCopy = New-StopScriptCopy
$script:StopCopyDir = Split-Path -Parent $script:StopCopy.Script

function New-StopFixture {
    <#
    .SYNOPSIS
        偽のリポジトリの配置と、全部を差し替える overrides を作る。

    .PARAMETER Ports
        既定（押さえた閉じたポート）の代わりに使うポート。

    .PARAMETER V2EnvLines
        V2 の .env の行。

    .PARAMETER Omit
        overrides から外すキー（window_title_pattern, ports.<キー>, repo_root）。

    .OUTPUTS
        PSCustomObject（Dir, RepoRoot, Ports, OverridesPath）
    #>
    param(
        [hashtable]$Ports = @{},
        [string[]]$V2EnvLines = @(),
        [string[]]$Omit = @()
    )

    $sandbox = New-TestSandbox
    $repoRoot = Join-Path $sandbox "repos"
    $v2Dir = Join-Path $repoRoot "aibyss-nautilus-v2"
    New-Item -ItemType Directory -Force -Path $v2Dir, (Join-Path $repoRoot "aibyss-coral-chronicle") | Out-Null
    if ($V2EnvLines.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $v2Dir ".env") -Value $V2EnvLines -Encoding UTF8
    }

    $allPorts = @{}
    foreach ($name in @("Redis", "Voicevox", "C2Dev", "C2Prod", "V2", "Irodori")) {
        $allPorts[$name] = if ($Ports.ContainsKey($name)) { $Ports[$name] } else { New-ReservedTcpPort }
        if ($allPorts[$name] -in $script:RealPorts) {
            throw "実ポートへ向けています: $name = $($allPorts[$name])"
        }
    }

    $overrides = @{
        repo_root            = $repoRoot
        ports                = @{}
        # GUID 入りなので、どの実の窓のタイトルとも一致しない。
        window_title_pattern = "^aibyss-test-$([guid]::NewGuid().ToString('N'))$"
        connect_timeout_ms   = 300
    }
    foreach ($name in $allPorts.Keys) {
        if ("ports.$name" -notin $Omit) {
            $overrides.ports[$name] = $allPorts[$name]
        }
    }
    foreach ($key in @("repo_root", "window_title_pattern")) {
        if ($key -in $Omit) {
            $overrides.Remove($key)
        }
    }
    $overridesPath = Join-Path $sandbox "overrides.json"
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    return [pscustomobject]@{ Dir = $sandbox; RepoRoot = $repoRoot; Ports = $allPorts; OverridesPath = $overridesPath }
}

function Get-PathWithoutRealDocker {
    <#
    .SYNOPSIS
        本物の docker のある場所を外した PATH を返す。

    .DESCRIPTION
        WHY: fake-tools が先頭にあれば偽物が呼ばれるが、stop は状態を変えるコマンドを流すので、
        偽物が消えたときに本物へ届かないようにしておく。

    .OUTPUTS
        string
    #>
    $kept = @($env:PATH -split ';' | Where-Object { $_ -and -not (Test-Path -LiteralPath (Join-Path $_ "docker.exe")) -and -not (Test-Path -LiteralPath (Join-Path $_ "docker.cmd")) })
    return (@($script:FakeToolsDir) + $kept) -join ';'
}

function Get-StoppedDockerRule {
    <#
    .SYNOPSIS
        デーモンは動いていて、VOICEVOX のコンテナは動いていないときの docker の振る舞いを返す。

    .PARAMETER Override
        先頭に足す振る舞い（先に一致したものが使われる）。

    .OUTPUTS
        hashtable の配列
    #>
    param([hashtable[]]$Override = @())
    return @($Override) + @(
        @{ match = "^info"; stdout = "29.0.0" },
        @{ match = "^ps --filter"; stdout = "" }
    )
}

function Invoke-StopServices {
    <#
    .SYNOPSIS
        偽のコマンドだけが見える状態で、stop-services.ps1 の写しを流す。

    .PARAMETER Fixture
        New-StopFixture の結果。

    .PARAMETER DockerRules
        docker の振る舞い。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Scenario）
    #>
    param($Fixture, [hashtable[]]$DockerRules = (Get-StoppedDockerRule), [string[]]$Arguments = @())

    Assert-True (Test-Path -LiteralPath (Join-Path $script:FakeToolsDir "docker.cmd")) "偽の docker がないまま流さない"
    $scenario = New-FakeToolScenario -Directory $Fixture.Dir -Rules @{ docker = $DockerRules }
    $environment = Get-FakeToolEnvironment -Scenario $scenario -Extra @{ PATH = Get-PathWithoutRealDocker }
    $result = Invoke-ChildScript -ScriptPath $script:StopCopy.Script -Environment $environment -Arguments (@("-OverridesPath", $Fixture.OverridesPath) + $Arguments)
    $text = "$($result.StdOut)`n$($result.StdErr)"
    Assert-NotMatch $text 'を閉じる' "テストのパターンに一致する窓はない"
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = $text; Scenario = $scenario }
}

function Start-DisposableListener {
    <#
    .SYNOPSIS
        高位ポートで listen する使い捨ての pwsh を起動する。stop-services が本当に止める相手。

    .DESCRIPTION
        上限の秒数で自分で終わるので、テストが途中で落ちても残らない。

    .PARAMETER Address
        待ち受けるアドレス。

    .PARAMETER ClosesConnections
        受け付けた接続を、こちらから先に閉じる（相手の接続を受けたサービスが閉じたときと同じ）。

    .OUTPUTS
        PSCustomObject（Process, Port）
    #>
    param([string]$Address = "127.0.0.1", [switch]$ClosesConnections)

    $port = Get-FreeTcpPort
    if ($port -in $script:RealPorts) {
        throw "実ポートです: $port"
    }
    $serve = if ($ClosesConnections) {
        "`$end = (Get-Date).AddSeconds(120); while ((Get-Date) -lt `$end) { if (`$l.Pending()) { `$l.AcceptTcpClient().Close() } else { Start-Sleep -Milliseconds 20 } }"
    } else {
        "Start-Sleep -Seconds 120"
    }
    $code = "`$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse('$Address'), $port); `$l.Start(); $serve"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($argument in @("-NoProfile", "-NonInteractive", "-Command", $code)) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $script:DisposableChildren.Add($process)

    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-TcpPort -Address $Address -Port $port -TimeoutMs 300)) {
        if ((Get-Date) -ge $deadline -or $process.HasExited) {
            throw "使い捨てのプロセスが listen しませんでした"
        }
        Start-Sleep -Milliseconds 100
    }
    return [pscustomobject]@{ Process = $process; Port = $port }
}

function Stop-DisposableListeners {
    <#
    .SYNOPSIS
        残っている使い捨てのプロセスを止める。
    #>
    foreach ($process in $script:DisposableChildren) {
        if (-not $process.HasExited) {
            $process.Kill()
        }
    }
    $script:DisposableChildren.Clear()
}

# ─── 1 つのポートを止める判定 ─────────────────────────────────

Invoke-TestCase "closed-port-is-already-stopped-without-looking-for-an-owner" {
    $failures = New-FailureList
    $looked = [ref]0
    $outcome = Stop-ListeningService -Label "C2" -Port (New-ReservedTcpPort) -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { $looked.Value++ } -StopProcess { throw "止めない" }
    Assert-Equal "already-stopped" $outcome
    Assert-Equal 0 $looked.Value "閉じていれば持ち主を探さない"
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "open-port-without-an-owner-is-a-failure-not-stopped" {
    # 一覧が listener を返さないだけで、動いているのに「停止済み」と言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $looked = [ref]0
    $stopped = [ref]$false
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -OwnerAttempts 3 -OwnerIntervalMs 10 `
        -FindOwner { $looked.Value++; @() } -StopProcess { $stopped.Value = $true }
    Assert-Equal "failed" $outcome
    Assert-Equal 3 $looked.Value "上限まで読み直す"
    Assert-False $stopped.Value
    Assert-Equal "C2" $failures[0].Name
    Assert-Match $failures[0].Reason "port $port は開いています"
}

Invoke-TestCase "owner-found-on-a-later-try-is-stopped" {
    $port = Get-FreeTcpPort
    $listener = Start-FakeTcpListener -Port $port
    $failures = New-FailureList
    $looked = [ref]0
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -OwnerIntervalMs 10 `
        -FindOwner { $looked.Value++; if ($looked.Value -ge 3) { @(4242) } else { @() } } `
        -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId); $listener.Stop() }
    Assert-Equal "stopped" $outcome
    Assert-Equal 3 $looked.Value
    Assert-Equal 4242 $stoppedIds[0]
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "every-owner-of-the-port-is-stopped" {
    $port = Get-FreeTcpPort
    $listener = Start-FakeTcpListener -Port $port
    $failures = New-FailureList
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242, 4243) } -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId); if ($stoppedIds.Count -eq 2) { $listener.Stop() } }
    Assert-Equal "stopped" $outcome
    Assert-Equal 2 $stoppedIds.Count
}

Invoke-TestCase "stop-error-is-a-failure" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242) } -StopProcess { throw "access denied" }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason '4242'
    Assert-Match $failures[0].Reason 'access denied'
}

Invoke-TestCase "port-still-open-after-stopping-is-a-failure" {
    # Stop-Process が成功しても、ポートが閉じるまでは止まったと言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -CloseTimeoutSec 1 `
        -FindOwner { @(4242) } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "1 秒待っても port $port が閉じません"
}

Invoke-TestCase "port-still-open-on-a-specific-address-is-a-failure" {
    # 特定の NIC だけで待ち受ける V2 は、127.0.0.1 で確かめると閉じて見える。同じアドレスで確かめないと、
    # 動いたままなのに止まったと言ってしまう。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.2")
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "V2 HUD" -Address "127.0.0.2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -CloseTimeoutSec 1 `
        -FindOwner { @(4242) } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "1 秒待っても port $port が閉じません"
}

# ─── 窓を閉じる対象 ───────────────────────────────────────────

Invoke-TestCase "window-pattern-matches-only-the-service-windows" {
    # 既定のパターンそのものを、本物のプロセスに触らず偽のプロセスの一覧で確かめる。
    # 配置を差し替えるので、手元の .env は読まない。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $pattern = (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath).WindowTitlePattern

    $processes = @(
        [pscustomobject]@{ Id = 1; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-dev" },
        [pscustomobject]@{ Id = 2; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-prod" },
        [pscustomobject]@{ Id = 3; ProcessName = "pwsh"; MainWindowTitle = "aibyss-v2-dev" },
        [pscustomobject]@{ Id = 4; ProcessName = "powershell"; MainWindowTitle = "aibyss-irodori-prod" },
        # bat の窓のタイトルは aibyss。stop を流している窓自身を閉じない。
        [pscustomobject]@{ Id = 5; ProcessName = "pwsh"; MainWindowTitle = "aibyss" },
        [pscustomobject]@{ Id = 6; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c3-dev" },
        [pscustomobject]@{ Id = 7; ProcessName = "pwsh"; MainWindowTitle = "memo aibyss-c2-dev" },
        [pscustomobject]@{ Id = 8; ProcessName = "pwsh"; MainWindowTitle = "" }
    )
    $found = @(Find-ServiceWindowProcess -Processes $processes -TitlePattern $pattern | ForEach-Object { $_.Id })
    Assert-Equal "1,2,3,4" ($found -join ",")
}

Invoke-TestCase "a-terminal-showing-a-service-tab-is-not-closed" {
    # Windows Terminal は前面のタブのタイトルを自分の窓のタイトルとして持つ。止めると他のタブごと閉じる。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $pattern = (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath).WindowTitlePattern

    $processes = @(
        [pscustomobject]@{ Id = 1; ProcessName = "WindowsTerminal"; MainWindowTitle = "aibyss-c2-dev" },
        [pscustomobject]@{ Id = 2; ProcessName = "conhost"; MainWindowTitle = "aibyss-v2-dev" },
        [pscustomobject]@{ Id = 3; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-dev" }
    )
    $found = @(Find-ServiceWindowProcess -Processes $processes -TitlePattern $pattern | ForEach-Object { $_.Id })
    Assert-Equal "3" ($found -join ",")
}

Invoke-TestCase "window-pattern-is-not-written-in-the-script" {
    # 差し替えを素通りして実の窓へ届かないように、パターンは設定からだけ読む。
    Assert-NotMatch (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "stop-services.ps1") -Raw -Encoding UTF8) 'c2\|v2\|irodori'
}

Invoke-TestCase "missing-overrides-are-named" {
    $complete = New-StopFixture
    Assert-Equal 0 @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $complete.OverridesPath)).Count

    # ポートは ports か default_ports のどちらかで差し替えてあればよい（.env も偽の配置のものを読む）。
    $sandbox = New-TestSandbox
    $viaDefaults = Join-Path $sandbox "overrides.json"
    @{
        repo_root            = $sandbox
        window_title_pattern = "^aibyss-test$"
        ports                = @{ Redis = 20001; Voicevox = 20002; Irodori = 20003 }
        default_ports        = @{ C2Dev = 20004; C2Prod = 20005; V2 = 20006 }
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $viaDefaults -Encoding UTF8
    Assert-Equal 0 @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $viaDefaults)).Count

    foreach ($key in @("window_title_pattern", "repo_root", "ports.Irodori", "ports.C2Prod")) {
        $fixture = New-StopFixture -Omit @($key)
        $missing = @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:StopCopyDir -OverridesPath $fixture.OverridesPath))
        Assert-True ($key -in $missing) "$key が足りないと分かる: $($missing -join ', ')"
    }

    $v2 = New-StopFixture -Omit @("ports.V2")
    $missing = @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:StopCopyDir -OverridesPath $v2.OverridesPath))
    Assert-True ("ports.V2Dev" -in $missing)
    Assert-True ("ports.V2Prod" -in $missing)
}

# ─── stop-services.ps1 全体 ───────────────────────────────────

Invoke-TestCase "incomplete-overrides-change-nothing" {
    # 足りないまま流すと実のポートや窓へ届くので、何もせずに終わる。
    $child = Start-DisposableListener
    foreach ($key in @("window_title_pattern", "repo_root", "ports.Irodori", "ports.Voicevox")) {
        $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port } -Omit @($key)
        $run = Invoke-StopServices -Fixture $fixture -Arguments @("-StopRedis")
        Assert-Equal 2 $run.ExitCode "$key $($run.Text)"
        Assert-Match $run.Text ([regex]::Escape($key))
        Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "docker へ進まない"
        Assert-False $child.Process.HasExited "プロセスを止めない: $key"
    }
}

Invoke-TestCase "all-stopped-exits-0-and-keeps-redis" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "C2 \(prod\) \(port $($fixture.Ports.C2Prod)\): 停止済み"
    Assert-Match $run.Text "C2 \(dev\) \(port $($fixture.Ports.C2Dev)\): 停止済み"
    Assert-Match $run.Text "V2 HUD \(port $($fixture.Ports.V2)\): 停止済み"
    Assert-Match $run.Text "irodori-TTS \(port $($fixture.Ports.Irodori)\): 停止済み"
    Assert-Match $run.Text '稼働継続'
    Assert-Match $run.Text '停止完了'
    Assert-NotMatch $run.Text '\[FAIL\]'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^(stop|compose)' }).Count
}

Invoke-TestCase "a-real-listener-is-really-stopped" {
    # Get-NetTCPConnection で持ち主を探し、Stop-Process で止め、接続で確かめる経路を本物で通す。
    $child = Start-DisposableListener
    $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port }
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "C2 \(dev\) \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
    Assert-False (Test-TcpPort -Port $child.Port -TimeoutMs 300)
}

Invoke-TestCase "closed-connections-on-the-port-do-not-get-in-the-way" {
    # サービスが先に閉じた接続は TIME_WAIT の行として一覧に残り、持ち主は PID 0 になる。待ち受けの行だけを
    # 選ばないと、Stop-Process が PID 0 で失敗して、動いているサービスを止められない。
    $child = Start-DisposableListener -ClosesConnections
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $client.ReceiveTimeout = 5000
        $client.Connect("127.0.0.1", $child.Port)
        # 相手が先に閉じたことを読んでから閉じる。TIME_WAIT は先に閉じた側に残る。
        Assert-Equal 0 $client.GetStream().Read([byte[]]::new(1), 0, 1)
    } finally {
        $client.Dispose()
    }

    $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port }
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "C2 \(dev\) \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
}

Invoke-TestCase "v2-on-a-specific-nic-is-stopped" {
    # 127.0.0.1 では届かないので、接続先を V2_HUD_HOST に合わせないと「停止済み」と言ってしまう。
    $child = Start-DisposableListener -Address "127.0.0.2"
    $fixture = New-StopFixture -Ports @{ V2 = $child.Port } -V2EnvLines @("V2_HUD_HOST=127.0.0.2")
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "V2 HUD \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
}

Invoke-TestCase "v2-of-both-modes-is-stopped" {
    $dev = Start-DisposableListener
    $prod = Start-DisposableListener
    $sandbox = New-StopFixture
    $overrides = Get-Content -LiteralPath $sandbox.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides.ports.Remove("V2")
    $overrides.ports["V2Dev"] = $dev.Port
    $overrides.ports["V2Prod"] = $prod.Port
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $sandbox.OverridesPath -Encoding UTF8
    $run = Invoke-StopServices -Fixture $sandbox
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($dev.Process.WaitForExit(5000)) "dev の V2"
    Assert-True ($prod.Process.WaitForExit(5000)) "prod の V2"
}

Invoke-TestCase "unreadable-port-is-listed-without-probing" {
    # ポートが分からなければ、既定のポートのプロセスを取り違えて止めない。
    $sandbox = New-StopFixture -Omit @("ports.V2") -V2EnvLines @("V2_HUD_PORT=not-a-port")
    $overrides = Get-Content -LiteralPath $sandbox.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides["default_ports"] = @{ V2 = New-ReservedTcpPort }
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $sandbox.OverridesPath -Encoding UTF8
    $run = Invoke-StopServices -Fixture $sandbox
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] V2: V2_HUD_PORT の値 'not-a-port' をポート番号として読めません"
    Assert-NotMatch $run.Text 'V2 HUD \(port'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "ipv6-host-is-listed" {
    # 接続で確かめられないので、動いているかが分からない。「停止済み」と言わない。
    $fixture = New-StopFixture -V2EnvLines @("V2_HUD_HOST=::1")
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*IPv4 のアドレスを書いてください'
}

Invoke-TestCase "voicevox-running-is-stopped-by-docker" {
    $fixture = New-StopFixture
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 0 }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -eq "stop aibyss-voicevox" }).Count
}

Invoke-TestCase "voicevox-stop-failure-is-listed-and-not-reported-as-stopped" {
    $fixture = New-StopFixture
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 1; stderr = "error during stop" }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX: docker stop が失敗しました \(exit 1\)'
    Assert-NotMatch $run.Text 'VOICEVOX \(docker\): 停止'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "voicevox-port-still-open-after-docker-stop-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 0 }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] VOICEVOX: .*port $port"
}

Invoke-TestCase "voicevox-container-not-running-is-not-a-failure" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止済み'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^stop' }).Count
}

Invoke-TestCase "voicevox-port-open-without-the-container-is-pointed-out" {
    # 別の経路で動かしている VOICEVOX は止めない。ただし「停止済み」とも言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "port $port は開いていますが、コンテナ aibyss-voicevox は動いていません"
    Assert-NotMatch $run.Text 'VOICEVOX \(docker\): 停止済み'
}

Invoke-TestCase "docker-ps-unreadable-is-listed" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^ps --filter"; exit = 1 }))
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX: docker ps を読めません'
}

Invoke-TestCase "redis-stops-in-the-workspace-directory" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 0 })) -Arguments @("-StopRedis")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'Redis: 停止'
    $compose = @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose' })
    Assert-Equal 1 $compose.Count
    Assert-Equal $script:StopCopy.WsDir $compose[0].cwd "compose ファイルのある場所で流す"
}

Invoke-TestCase "redis-stop-failure-is-listed-and-not-reported-as-stopped" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 1; stderr = "no such service: redis" })) -Arguments @("-StopRedis")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] Redis: docker compose stop が失敗しました \(exit 1\)'
    Assert-NotMatch $run.Text 'Redis: 停止'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "redis-port-still-open-after-compose-stop-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Redis = $port }
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 0 })) -Arguments @("-StopRedis")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] Redis: .*port $port"
}

Invoke-TestCase "docker-down-with-closed-ports-is-not-a-failure" {
    # Docker Desktop が止まっていればコンテナも動いていない。止めるものがないので赤くしない。
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules @(@{ match = "^info"; exit = 1; stderr = "Cannot connect to the Docker daemon" }) -Arguments @("-StopRedis")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止済み'
    Assert-Match $run.Text 'Redis: 停止済み'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker").Count "docker info だけ"
}

Invoke-TestCase "docker-down-with-an-open-port-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $run = Invoke-StopServices -Fixture $fixture -DockerRules @(@{ match = "^info"; exit = 1 })
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] VOICEVOX: port $port は開いていますが"
}

Invoke-TestCase "real-windows-are-untouched" {
    # 最後に確かめる。ここまでのどのテストも、実のサービスの窓を閉じていない。
    $after = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    foreach ($id in $script:RealWindowsBefore) {
        Assert-True ($id -in $after) "実の窓のプロセスが消えました: $id"
    }
}

Stop-DisposableListeners
Complete-TestFile -ResultPath $ResultPath
