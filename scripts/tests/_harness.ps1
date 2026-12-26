# ──────────────────────────────────────────────────────────────
# pwsh だけで動く小さなテストの土台
# ──────────────────────────────────────────────────────────────
# WHY: Pester は Windows 標準の版が古く、入れ直しを前提にすると「clone してすぐ流す」ができない。
#      必要なのは判定と集計だけなので、ここで賄う。
#
# 実サービスには触らない。ポートはすべて空きを確かめた高位ポートで、LAN 側のアドレスの代わりに
# 127.0.0.2 を使い（同じ loopback なので外へ出ない）、docker などのコマンドは PATH の先頭に置いた偽物で受ける。

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$script:TestsDir = $PSScriptRoot
$script:ScriptsDir = Split-Path -Parent $PSScriptRoot
$script:FakeToolsDir = Join-Path $PSScriptRoot "fake-tools"
$script:TestCases = [System.Collections.Generic.List[pscustomobject]]::new()
$script:Sandboxes = [System.Collections.Generic.List[string]]::new()
$script:FakeServers = [System.Collections.Generic.List[object]]::new()
$script:ChildWrapper = Join-Path $PSScriptRoot "pwsh-utf8.cmd"

# テストが使うポートの範囲と、次に試す番号（Get-FreeTcpPort を参照）。
$script:TestPortFirst = 40000
$script:TestPortLast = 46999
$script:NextTestPort = Get-Random -Minimum $script:TestPortFirst -Maximum ($script:TestPortLast + 1)

. (Join-Path $script:ScriptsDir "lib/native.ps1")

# ─── 判定 ─────────────────────────────────────────────────────

function Invoke-TestCase {
    <#
    .SYNOPSIS
        テストを 1 件流し、成否を記録する。

    .PARAMETER Name
        テストの名前。失敗の ID になるので、英数字とハイフンで短く付ける。

    .PARAMETER Body
        テストの本体。Assert-* の失敗や例外で失敗になる。
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][scriptblock]$Body
    )

    try {
        $null = & $Body
        $script:TestCases.Add([pscustomobject]@{ Name = $Name; Passed = $true; Message = "" })
        Write-Host "  [PASS] $Name" -ForegroundColor Green
    } catch {
        $message = "$($_.Exception.Message) (line $($_.InvocationInfo.ScriptLineNumber))"
        $script:TestCases.Add([pscustomobject]@{ Name = $Name; Passed = $false; Message = $message })
        Write-Host "  [FAIL] $Name" -ForegroundColor Red
        Write-Host "         $message" -ForegroundColor Red
    }
}

function Assert-True {
    <#
    .SYNOPSIS
        値が真であることを確かめる。

    .PARAMETER Value
        確かめる値。

    .PARAMETER Message
        失敗時の説明。
    #>
    param($Value, [string]$Message = "真であるはず")
    if (-not $Value) {
        throw "Assert-True: $Message"
    }
}

function Assert-False {
    <#
    .SYNOPSIS
        値が偽であることを確かめる。

    .PARAMETER Value
        確かめる値。

    .PARAMETER Message
        失敗時の説明。
    #>
    param($Value, [string]$Message = "偽であるはず")
    if ($Value) {
        throw "Assert-False: $Message"
    }
}

function Assert-Equal {
    <#
    .SYNOPSIS
        2 つの値が等しいことを確かめる。

    .PARAMETER Expected
        期待する値。

    .PARAMETER Actual
        実際の値。

    .PARAMETER Message
        失敗時の説明。
    #>
    param($Expected, $Actual, [string]$Message = "")
    if ($Expected -ne $Actual) {
        throw "Assert-Equal: 期待 [$Expected] / 実際 [$Actual] $Message"
    }
}

function Assert-Match {
    <#
    .SYNOPSIS
        文字列が正規表現に一致することを確かめる。

    .PARAMETER Text
        確かめる文字列。

    .PARAMETER Pattern
        正規表現。

    .PARAMETER Message
        失敗時の説明。
    #>
    param([AllowEmptyString()][string]$Text, [string]$Pattern, [string]$Message = "")
    if ($Text -notmatch $Pattern) {
        throw "Assert-Match: [$Pattern] に一致しません $Message`n--- 実際 ---`n$Text"
    }
}

function Assert-NotMatch {
    <#
    .SYNOPSIS
        文字列が正規表現に一致しないことを確かめる。

    .PARAMETER Text
        確かめる文字列。

    .PARAMETER Pattern
        正規表現。

    .PARAMETER Message
        失敗時の説明。
    #>
    param([AllowEmptyString()][string]$Text, [string]$Pattern, [string]$Message = "")
    if ($Text -match $Pattern) {
        throw "Assert-NotMatch: [$Pattern] に一致してはいけません $Message`n--- 実際 ---`n$Text"
    }
}

function Assert-Throws {
    <#
    .SYNOPSIS
        処理が例外を投げることを確かめる。

    .PARAMETER Body
        確かめる処理。

    .PARAMETER Message
        失敗時の説明。
    #>
    param([scriptblock]$Body, [string]$Message = "例外になるはず")
    $thrown = $false
    try {
        $null = & $Body
    } catch {
        $thrown = $true
    }
    if (-not $thrown) {
        throw "Assert-Throws: $Message"
    }
}

function Complete-TestFile {
    <#
    .SYNOPSIS
        結果を集計して json へ書き、失敗があれば exit 1 で終わる。

    .PARAMETER ResultPath
        結果 json の書き出し先。空なら書かない。
    #>
    param([string]$ResultPath = "")

    Stop-FakeServers
    Remove-TestSandboxes

    $failed = @($script:TestCases | Where-Object { -not $_.Passed })
    if ($ResultPath) {
        [ordered]@{
            total  = $script:TestCases.Count
            failed = @($failed | ForEach-Object { $_.Name })
        } | ConvertTo-Json | Set-Content -LiteralPath $ResultPath -Encoding UTF8
    }
    Write-Host "  $($script:TestCases.Count - $failed.Count) / $($script:TestCases.Count) passed" -ForegroundColor $(if ($failed.Count -gt 0) { "Red" } else { "Green" })
    exit $(if ($failed.Count -gt 0) { 1 } else { 0 })
}

# ─── 一時ディレクトリ ─────────────────────────────────────────

function New-TestSandbox {
    <#
    .SYNOPSIS
        テスト用の一時ディレクトリを作る。テストファイルの終わりに消す。

    .DESCRIPTION
        AIBYSS_TEST_TMP があればその下に、なければ OS の一時ディレクトリの下に作る。

    .OUTPUTS
        string（ディレクトリのパス）
    #>
    $root = if ($env:AIBYSS_TEST_TMP) { $env:AIBYSS_TEST_TMP } else { [System.IO.Path]::GetTempPath() }
    $path = Join-Path $root "aibyss-test-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
    New-Item -ItemType Directory -Force -Path $path | Out-Null
    $script:Sandboxes.Add($path)
    return $path
}

function Remove-TestSandboxes {
    <#
    .SYNOPSIS
        New-TestSandbox で作ったディレクトリを消す。
    #>
    foreach ($path in $script:Sandboxes) {
        Remove-Item -LiteralPath $path -Recurse -Force -ErrorAction SilentlyContinue
    }
    $script:Sandboxes.Clear()
}

# ─── 偽のサーバ ───────────────────────────────────────────────

function Get-FreeTcpPort {
    <#
    .SYNOPSIS
        空いている高位ポートを 1 つ選んで返す。同じテストファイルの中では、同じ番号を 2 回返さない。

    .DESCRIPTION
        WHY: 番号を OS に選ばせると、Windows では 49152 以降が返る。ここは、ほかのプログラムが外へつなぐたびに OS が
        配る範囲でもある。番号を返してから偽のサーバが開くまでの間に取られると、「別のプロセスが使用中です」となり、
        調べたいことと関係なくテストが落ちる。配る範囲の外から選べば、取られない。

    .OUTPUTS
        int
    #>
    foreach ($null in $script:TestPortFirst..$script:TestPortLast) {
        $port = $script:NextTestPort
        $script:NextTestPort = if ($port -ge $script:TestPortLast) { $script:TestPortFirst } else { $port + 1 }
        # listen はしない（外から届くアドレスで listen すると、Windows のファイアウォールが許可を尋ねてくる）。
        $socket = [System.Net.Sockets.Socket]::new([System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.SocketType]::Stream, [System.Net.Sockets.ProtocolType]::Tcp)
        $socket.ExclusiveAddressUse = $true
        try {
            $socket.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, $port))
            return $port
        } catch [System.Net.Sockets.SocketException] {
            # 使用中か、Windows が予約している番号。次を試す。
            $null = $_
        } finally {
            $socket.Dispose()
        }
    }
    throw "$($script:TestPortFirst)〜$($script:TestPortLast) に、空いているポートがありません"
}

function New-ReservedTcpPort {
    <#
    .SYNOPSIS
        空きの高位ポートを bind だけして押さえ、番号を返す。接続は拒否される（閉じたポートと同じ）。

    .DESCRIPTION
        WHY: stop-services はポートが開いていれば持ち主を止める。Get-FreeTcpPort は番号を返した時点で
        手放すので、閉じているはずのポートを別のプログラムが偶然使い始めると、それを止めてしまう。
        listen せずに持ち続ければ、テストの間は他のプログラムがこのポートを使えない。

    .OUTPUTS
        int
    #>
    $socket = [System.Net.Sockets.Socket]::new([System.Net.Sockets.AddressFamily]::InterNetwork, [System.Net.Sockets.SocketType]::Stream, [System.Net.Sockets.ProtocolType]::Tcp)
    $socket.ExclusiveAddressUse = $true
    $socket.Bind([System.Net.IPEndPoint]::new([System.Net.IPAddress]::Any, 0))
    $script:FakeServers.Add($socket)
    return $socket.LocalEndPoint.Port
}

function Start-FakeTcpListener {
    <#
    .SYNOPSIS
        接続を受けるだけの TCP リスナーを立てる。

    .DESCRIPTION
        接続の成否だけを確かめるテスト用。accept しなくても TCP の接続は OS が成立させる。

    .PARAMETER Port
        ポート。

    .PARAMETER Address
        待ち受けるアドレス（127.0.0.2 は LAN 側のアドレスの代わり）。
    #>
    param(
        [Parameter(Mandatory)][int]$Port,
        [string]$Address = "127.0.0.1"
    )

    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse($Address), $Port)
    $listener.Start()
    $script:FakeServers.Add($listener)
    return $listener
}

function Start-FakeHttpServer {
    <#
    .SYNOPSIS
        loopback の高位ポートで応答する偽の HTTP サーバを立てる。

    .DESCRIPTION
        別のランスペースで HttpListener を回すので、同じプロセスから子プロセスを起動して待てる。
        127.0.0.1 のプレフィクスなので LAN 側へは開かない。

    .PARAMETER Routes
        パスごとの応答。@{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } } の形。
        Query を付けると、クエリ文字列がその正規表現に一致するときだけ使う（同じパスを配列で複数書ける）。
        Bodies を付けると、呼ばれるたびに次の本文を返し、最後のものを返し続ける（後から揃う相手の代わり）。
        呼ばれた回数は、同じ hashtable の Calls に入る。

    .PARAMETER Port
        ポート。省略時は空きを選ぶ。

    .PARAMETER Address
        待ち受ける loopback のアドレス。

    .OUTPUTS
        PSCustomObject（Port, Url）
    #>
    param(
        [Parameter(Mandatory)][hashtable]$Routes,
        [int]$Port = 0,
        [string]$Address = "127.0.0.1"
    )

    if ($Port -eq 0) {
        $Port = Get-FreeTcpPort
    }
    $listener = [System.Net.HttpListener]::new()
    $listener.Prefixes.Add("http://${Address}:$Port/")
    $listener.Start()

    $runner = [powershell]::Create()
    [void]$runner.AddScript({
        param($Listener, $Routes)
        while ($Listener.IsListening) {
            try {
                $context = $Listener.GetContext()
            } catch {
                break
            }
            $route = $null
            foreach ($candidate in @($Routes[$context.Request.Url.AbsolutePath])) {
                if ($null -eq $candidate) { continue }
                if (-not $candidate.ContainsKey("Query") -or $context.Request.Url.Query -match $candidate["Query"]) {
                    $route = $candidate
                    break
                }
            }
            $status = if ($route) { [int]$route["Status"] } else { 404 }
            $body = if ($route) { [string]$route["Body"] } else { '{"detail":"Not Found"}' }
            if ($route -and $route.ContainsKey("Bodies")) {
                $calls = [int]$route["Calls"]
                $route["Calls"] = $calls + 1
                $bodies = @($route["Bodies"])
                $body = [string]$bodies[[Math]::Min($calls, $bodies.Count - 1)]
            }
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
            $context.Response.StatusCode = $status
            $context.Response.ContentType = "application/json"
            $context.Response.ContentLength64 = $bytes.Length
            $context.Response.OutputStream.Write($bytes, 0, $bytes.Length)
            $context.Response.Close()
        }
    }).AddArgument($listener).AddArgument($Routes)
    $handle = $runner.BeginInvoke()

    $server = [pscustomobject]@{ Port = $Port; Url = "http://${Address}:$Port"; Listener = $listener; Runner = $runner; Handle = $handle }
    $script:FakeServers.Add($server)
    return $server
}

function Stop-FakeServers {
    <#
    .SYNOPSIS
        立てた偽のサーバを全部止める。
    #>
    foreach ($server in $script:FakeServers) {
        if ($server -is [System.Net.Sockets.TcpListener]) {
            $server.Stop()
            continue
        }
        if ($server -is [System.Net.Sockets.Socket]) {
            $server.Dispose()
            continue
        }
        try { $server.Listener.Stop() } catch { $null = $_ }
        try { $server.Listener.Close() } catch { $null = $_ }
        try { $server.Runner.Stop() } catch { $null = $_ }
        $server.Runner.Dispose()
    }
    $script:FakeServers.Clear()
}

# ─── 偽のコマンド ─────────────────────────────────────────────

function New-FakeToolScenario {
    <#
    .SYNOPSIS
        偽のコマンド（fake-tools）の振る舞いを書いたファイルを作る。

    .PARAMETER Directory
        シナリオと呼び出しの記録を置くディレクトリ。

    .PARAMETER Rules
        コマンドごとの振る舞い。@{ docker = @( @{ match = "^info"; stdout = "29.0.0"; exit = 0 } ) } の形。
        上から順に引数全体を正規表現で比べ、最初に一致したものを使う。一致がなければ exit 97。
        使えるキーは fake-tools/fake-tool.ps1 を参照。

    .PARAMETER CaptureEnv
        呼び出しの記録に残す環境変数の名前。

    .OUTPUTS
        PSCustomObject（ScenarioPath, LogPath）
    #>
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][hashtable]$Rules,
        [string[]]$CaptureEnv = @()
    )

    $scenarioPath = Join-Path $Directory "fake-scenario.json"
    $logPath = Join-Path $Directory "fake-calls.jsonl"
    @{ log = $logPath; capture_env = @($CaptureEnv); tools = $Rules } |
        ConvertTo-Json -Depth 8 | Set-Content -LiteralPath $scenarioPath -Encoding UTF8
    return [pscustomobject]@{ ScenarioPath = $scenarioPath; LogPath = $logPath }
}

function Read-FakeToolCalls {
    <#
    .SYNOPSIS
        偽のコマンドの呼び出しの記録を読む。

    .PARAMETER Scenario
        New-FakeToolScenario の結果。

    .PARAMETER Tool
        絞り込むコマンド名。

    .OUTPUTS
        PSCustomObject（tool, args, joined, cwd, env）の配列
    #>
    param(
        [Parameter(Mandatory)]$Scenario,
        [string]$Tool = ""
    )

    if (-not (Test-Path -LiteralPath $Scenario.LogPath)) {
        return @()
    }
    $calls = [System.Collections.Generic.List[object]]::new()
    foreach ($line in (Get-Content -LiteralPath $Scenario.LogPath -Encoding UTF8)) {
        if (-not $line.Trim()) { continue }
        $call = $line | ConvertFrom-Json
        if (-not $Tool -or $call.tool -eq $Tool) {
            $calls.Add($call)
        }
    }
    return $calls.ToArray()
}

function Get-FakeToolEnvironment {
    <#
    .SYNOPSIS
        偽のコマンドを優先する子プロセス用の環境を返す。

    .PARAMETER Scenario
        New-FakeToolScenario の結果。

    .PARAMETER Extra
        追加の環境変数。

    .OUTPUTS
        hashtable
    #>
    param(
        [Parameter(Mandatory)]$Scenario,
        [hashtable]$Extra = @{}
    )

    $environment = @{
        PATH               = "$script:FakeToolsDir;$env:PATH"
        FAKE_TOOL_SCENARIO = $Scenario.ScenarioPath
        # 手元のシェルの設定が判定に混ざらないようにする。
        V2_HUD_HOST        = $null
        REDIS_STREAM_KEY   = $null
        V2_HUD_PORT        = $null
        C2_API_PORT        = $null
    }
    foreach ($name in $Extra.Keys) {
        $environment[$name] = $Extra[$name]
    }
    return $environment
}

# ─── 子プロセス ───────────────────────────────────────────────

function Wait-ProcessExit {
    <#
    .SYNOPSIS
        プロセスが終わるまで待つ。

    .PARAMETER ProcessId
        プロセスの ID。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        bool（上限までに終わったか）
    #>
    param(
        [Parameter(Mandatory)][int]$ProcessId,
        [int]$TimeoutSec = 5
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) {
        if ((Get-Date) -ge $deadline) {
            return $false
        }
        Start-Sleep -Milliseconds 100
    }
    return $true
}

function ConvertTo-QuotedArgument {
    <#
    .SYNOPSIS
        引数を、Windows の標準の読み方で 1 つの引数へ戻る形に引用する。

    .DESCRIPTION
        " の前の \ を倍にして " を \" にし、末尾の \ も倍にしてから、全体を " で包む。

    .PARAMETER Value
        引数。

    .OUTPUTS
        string
    #>
    param([AllowEmptyString()][string]$Value = "")

    $escaped = $Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1'
    return "`"$escaped`""
}

function Invoke-ChildScript {
    <#
    .SYNOPSIS
        スクリプトを別の pwsh で -File 実行し、終了コードと出力を返す。

    .DESCRIPTION
        子は pwsh-utf8.cmd から起動して console を UTF-8 にし、出力も常に UTF-8 で読む。
        WHY: 窓のない子の console は機械の既定のコードページで動く。テストは日本語の出力を比べるので、日本語を
        表せないコードページ（英語版 Windows の 437 など）では、実装が正しくても ? に潰れて赤くなる。

        コマンドラインは環境変数で渡す。
        WHY: cmd の引数へ渡すと cmd が読み直すので、& を含むパスなどで割れ、終了コードまで変わる。

    .PARAMETER ScriptPath
        実行するスクリプト。

    .PARAMETER Arguments
        スクリプトへの引数。

    .PARAMETER Environment
        子プロセスへの環境の変更。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        Invoke-NativeCapture の結果
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$Arguments = @(),
        [hashtable]$Environment = @{},
        [int]$TimeoutSec = 120
    )

    $pwsh = (Get-Process -Id $PID).Path
    $commandLine = @($pwsh, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", $ScriptPath) + $Arguments
    $childEnvironment = @{}
    foreach ($name in $Environment.Keys) {
        $childEnvironment[$name] = $Environment[$name]
    }
    $childEnvironment["AIBYSS_CHILD_COMMAND"] = @($commandLine | ForEach-Object { ConvertTo-QuotedArgument -Value $_ }) -join " "
    return Invoke-NativeCapture -FilePath $script:ChildWrapper -Environment $childEnvironment -TimeoutSec $TimeoutSec
}
