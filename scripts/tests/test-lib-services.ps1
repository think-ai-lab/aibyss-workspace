# 起動の判定の本体のテスト。窓を開く処理は偽物で受けるので、窓は開かない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("net", "health", "failures", "ports", "docker", "config", "services")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$realPath = $env:PATH
$env:PATH = "$script:FakeToolsDir;$realPath"

function Use-FakeTools {
    <#
    .SYNOPSIS
        このプロセスの docker と netsh を偽物へ向ける。

    .PARAMETER Docker
        docker の振る舞い。

    .PARAMETER NetshText
        netsh の出力。

    .OUTPUTS
        New-FakeToolScenario の結果
    #>
    param([hashtable[]]$Docker = @(), [string]$NetshText = "")
    $scenario = New-FakeToolScenario -Directory (New-TestSandbox) -Rules @{
        docker = $Docker
        netsh  = @(@{ match = "excludedportrange"; stdout = $NetshText })
    }
    $env:FAKE_TOOL_SCENARIO = $scenario.ScenarioPath
    return $scenario
}

function New-TestConfig {
    <#
    .SYNOPSIS
        実ポートへ繋がらない設定を作る。

    .PARAMETER VoicevoxPort
        VOICEVOX のポート。

    .OUTPUTS
        Get-SuiteConfig の結果
    #>
    param([int]$VoicevoxPort = 0)
    if ($VoicevoxPort -eq 0) {
        $VoicevoxPort = Get-FreeTcpPort
    }
    $path = Join-Path (New-TestSandbox) "overrides.json"
    @{
        ports              = @{
            Redis = Get-FreeTcpPort; Voicevox = $VoicevoxPort; C2Dev = Get-FreeTcpPort
            C2Prod = Get-FreeTcpPort; V2 = Get-FreeTcpPort; Irodori = Get-FreeTcpPort
        }
        wait_sec           = @{ Voicevox = 1; Irodori = 1; C2 = 1; V2 = 1 }
        lan_addresses      = @("127.0.0.2")
        connect_timeout_ms = 500
        lan_timeout_ms     = 400
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $path -Encoding UTF8
    return Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $path
}

# ─── Invoke-HttpServiceStep ───────────────────────────────────

Invoke-TestCase "step-healthy-service-is-skipped-without-starting" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } }
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "C2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -StartAction { $started.Value = $true }
    Assert-Equal "running" $step.Outcome
    Assert-False $started.Value "窓を開かない"
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-503-is-a-failure-and-does-not-start" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","reason":"consumer_stopped"}' } }
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "C2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -StartAction { $started.Value = $true }
    Assert-Equal "failed" $step.Outcome
    Assert-False $started.Value "ポートが塞がっているので窓を開かない"
    Assert-Equal "C2" $failures[0].Name
    Assert-Match $failures[0].Reason 'consumer_stopped'
}

Invoke-TestCase "step-disabled-is-a-failure" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"disabled"}' } }
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "C2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -StartAction { }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason 'REDIS_URL'
}

Invoke-TestCase "step-other-stream-is-a-failure-and-does-not-start" {
    # V2 は dev と prod でポートが同じ。別のモードの V2 をスキップすると、本番の字幕が出ない。
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev"}' } }
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "V2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -ExpectedStream "aibyss:events" -StartAction { $started.Value = $true }
    Assert-Equal "failed" $step.Outcome
    Assert-False $started.Value "窓を開かない"
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason "port $($server.Port) は aibyss:events-dev を読んでいます \(期待: aibyss:events\)"
    Assert-Match $failures[0].Reason '別のモードで動いています'
    Assert-Match ($failures[0].Detail -join " ") 'aibyss stop で止めてから流し直してください'
}

Invoke-TestCase "step-matching-stream-is-skipped" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events"}' } }
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "V2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -ExpectedStream "aibyss:events" -StartAction { throw "開かない" }
    Assert-Equal "running" $step.Outcome
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-ok-without-stream-is-an-old-process" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } }
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "V2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -ExpectedStream "aibyss:events" -StartAction { $started.Value = $true }
    Assert-Equal "failed" $step.Outcome
    Assert-False $started.Value
    Assert-Match $failures[0].Reason '古いプロセス'
    Assert-Match ($failures[0].Detail -join " ") 'aibyss stop'
}

Invoke-TestCase "step-without-expected-stream-does-not-compare" {
    # irodori の /health には stream がない。
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } }
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "irodori-TTS" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -StartAction { throw "開かない" }
    Assert-Equal "running" $step.Outcome
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-started-on-the-other-stream-is-a-failure" {
    # 起動した窓の .env が読み取りと食い違っているときも、起動確認で止める。
    [void](Use-FakeTools)
    $port = Get-FreeTcpPort
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "V2" -Port $port -Failures $failures -ConnectTimeoutMs 300 -WaitSec 10 -ExpectedStream "aibyss:events" -StartAction {
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev"}' } })
    }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason '別のモードで動いています'
}

Invoke-TestCase "step-started-without-stream-is-an-old-process" {
    [void](Use-FakeTools)
    $port = Get-FreeTcpPort
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "V2" -Port $port -Failures $failures -ConnectTimeoutMs 300 -WaitSec 10 -ExpectedStream "aibyss:events" -StartAction {
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } })
    }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason '古いプロセス'
}

Invoke-TestCase "step-started-on-the-expected-stream-is-started" {
    [void](Use-FakeTools)
    $port = Get-FreeTcpPort
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "V2" -Port $port -Failures $failures -ConnectTimeoutMs 300 -WaitSec 10 -ExpectedStream "aibyss:events" -StartAction {
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events"}' } })
    }
    Assert-Equal "started" $step.Outcome
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-started-disabled-says-why-at-once" {
    # 窓を開いた後の disabled も、起動済みのときと同じ文言で、待たずに失敗にする。
    [void](Use-FakeTools)
    $port = Get-FreeTcpPort
    $failures = New-FailureList
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $step = Invoke-HttpServiceStep -Name "C2" -Port $port -Failures $failures -ConnectTimeoutMs 300 -WaitSec 30 -ExpectedStream "aibyss:events" -StartAction {
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"disabled","stream":"aibyss:events"}' } })
    }
    Assert-Equal "failed" $step.Outcome
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason '/health が disabled です。REDIS_URL が空で'
    Assert-NotMatch $failures[0].Reason '秒待っても'
    Assert-True ($watch.Elapsed.TotalSeconds -lt 15) "上限まで待たない: $($watch.Elapsed.TotalSeconds)"
}

Invoke-TestCase "step-listening-without-health-is-a-failure" {
    # /health のない古いプロセスや、別のプログラムがポートを使っているとき。
    $server = Start-FakeHttpServer -Routes @{}
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "V2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -StartAction { }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason 'HTTP 404'
}

Invoke-TestCase "step-closed-port-starts-and-waits-until-ok" {
    [void](Use-FakeTools)
    $port = Get-FreeTcpPort
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "C2" -Port $port -Failures $failures -ConnectTimeoutMs 300 -WaitSec 10 -StartAction {
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } })
    }
    Assert-Equal "started" $step.Outcome
    Assert-Equal "ok" $step.Health.State
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-start-without-health-attaches-the-excluded-range" {
    $port = Get-FreeTcpPort
    [void](Use-FakeTools -NetshText "      $($port - 1)       $($port + 1)     *`n")
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -WaitSec 1 -StartAction { $started.Value = $true }
    Assert-Equal "failed" $step.Outcome
    Assert-True $started.Value
    Assert-Match $failures[0].Reason '1 秒待っても'
    Assert-Match ($failures[0].Detail -join " ") "$($port - 1)\s+$($port + 1)"
}

Invoke-TestCase "step-start-failure-outside-a-range-has-no-range-line" {
    $port = Get-FreeTcpPort
    [void](Use-FakeTools -NetshText "      5985        5985`n")
    $failures = New-FailureList
    [void](Invoke-HttpServiceStep -Name "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -WaitSec 1 -StartAction { })
    Assert-Equal 0 @($failures[0].Detail).Count
}

Invoke-TestCase "step-start-action-error-is-a-failure" {
    [void](Use-FakeTools)
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "C2" -Port (Get-FreeTcpPort) -Failures $failures -ConnectTimeoutMs 200 -WaitSec 1 -StartAction { throw "boom" }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason 'boom'
}

Invoke-TestCase "step-missing-required-file-does-not-start" {
    [void](Use-FakeTools)
    $failures = New-FailureList
    $started = [ref]$false
    $missing = Join-Path (New-TestSandbox) ".env.dev"
    $step = Invoke-HttpServiceStep -Name "C2" -Port (Get-FreeTcpPort) -Failures $failures -ConnectTimeoutMs 200 -RequiredPaths @($missing) -StartAction { $started.Value = $true }
    Assert-Equal "failed" $step.Outcome
    Assert-False $started.Value
    Assert-Match $failures[0].Reason '\.env\.dev'
}

Invoke-TestCase "step-missing-required-file-is-a-failure-even-if-the-port-answers" {
    # .env.dev がないと、dev のポートとストリームは .env の値へ読み替わる。動いている本番のプロセスをスキップしない。
    [void](Use-FakeTools)
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events"}' } }
    $failures = New-FailureList
    $missing = Join-Path (New-TestSandbox) ".env.dev"
    $step = Invoke-HttpServiceStep -Name "C2" -Port $server.Port -Failures $failures -ConnectTimeoutMs 300 -ExpectedStream "aibyss:events" -RequiredPaths @($missing) -StartAction { throw "開かない" }
    Assert-Equal "failed" $step.Outcome
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason '起動に要るファイルがありません: .*\.env\.dev'
}

Invoke-TestCase "step-dry-run-does-not-start" {
    [void](Use-FakeTools)
    $failures = New-FailureList
    $started = [ref]$false
    $step = Invoke-HttpServiceStep -Name "C2" -Port (Get-FreeTcpPort) -Failures $failures -ConnectTimeoutMs 200 -DryRun -StartAction { $started.Value = $true }
    Assert-Equal "would-start" $step.Outcome
    Assert-False $started.Value
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "step-dry-run-reports-an-excluded-port" {
    $port = Get-FreeTcpPort
    [void](Use-FakeTools -NetshText "      $port       $port`n")
    $failures = New-FailureList
    $step = Invoke-HttpServiceStep -Name "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -DryRun -StartAction { }
    Assert-Equal "failed" $step.Outcome
    Assert-Match $failures[0].Reason 'bind'
}

Invoke-TestCase "step-dry-run-names-the-script-it-would-open" {
    [void](Use-FakeTools)
    $failures = New-FailureList
    $text = Invoke-HttpServiceStep -Name "C2" -Port (Get-FreeTcpPort) -Failures $failures -ConnectTimeoutMs 200 -DryRun -ScriptLabel "aibyss-coral-chronicle\scripts\run_prod.ps1" -StartAction { } 6>&1 | Out-String
    Assert-Match $text '\[dry-run\] C2 の窓を開き、aibyss-coral-chronicle\\scripts\\run_prod\.ps1 を流して'
}

# ─── REDIS_STREAM_KEY の値の確認 ──────────────────────────────

function New-StreamKeyServiceDir {
    <#
    .SYNOPSIS
        .env と .env.dev を置いた偽のサービスのディレクトリを作る。

    .PARAMETER EnvLines
        .env の行。$null なら .env を置かない。

    .PARAMETER EnvDevLines
        .env.dev の行。$null なら .env.dev を置かない。

    .OUTPUTS
        string（ディレクトリのパス）
    #>
    param([string[]]$EnvLines = @(), [string[]]$EnvDevLines = @())
    $directory = Join-Path (New-TestSandbox) "aibyss-nautilus-v2"
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    if ($null -ne $EnvLines) {
        [System.IO.File]::WriteAllLines((Join-Path $directory ".env"), [string[]]$EnvLines)
    }
    if ($null -ne $EnvDevLines) {
        [System.IO.File]::WriteAllLines((Join-Path $directory ".env.dev"), [string[]]$EnvDevLines)
    }
    return $directory
}

function Invoke-WithShellStreamKey {
    <#
    .SYNOPSIS
        このプロセスの REDIS_STREAM_KEY を差し替えて処理を流し、元へ戻す。

    .DESCRIPTION
        WHY: Get-ServiceEnvValue はプロセスの環境変数も読むので、流したシェルの値が結果を変えないようにする。

    .PARAMETER Value
        差し替える値。$null なら外す。

    .PARAMETER Body
        流す処理。
    #>
    param($Value, [Parameter(Mandatory)][scriptblock]$Body)
    $saved = $env:REDIS_STREAM_KEY
    $env:REDIS_STREAM_KEY = $Value
    try {
        & $Body
    } finally {
        $env:REDIS_STREAM_KEY = $saved
    }
}

Invoke-TestCase "stream-key-problem-matches-what-the-run-scripts-refuse" {
    $prodLine = "REDIS_STREAM_KEY=aibyss:events"
    $devLine = "REDIS_STREAM_KEY=aibyss:events-dev"
    # Expect は Reason の正規表現。$null は問題なし。
    $cases = @(
        @{ Mode = "dev"; Env = @(); Dev = @(); Expect = '未設定です' },
        @{ Mode = "dev"; Env = @($prodLine); Dev = @("REDIS_STREAM_KEY="); Expect = '空です' },
        @{ Mode = "dev"; Env = @($prodLine); Dev = @('REDIS_STREAM_KEY="   "'); Expect = '空です' },
        @{ Mode = "dev"; Env = @(); Dev = @($prodLine); Expect = '本番の aibyss:events です' },
        @{ Mode = "dev"; Env = @($prodLine); Dev = @(); Expect = '本番の aibyss:events です' },
        @{ Mode = "dev"; Env = @(); Dev = @("REDIS_STREAM_KEY=AIBYSS:EVENTS"); Expect = '本番の aibyss:events です' },
        @{ Mode = "dev"; Env = @($prodLine); Dev = @($devLine); Expect = $null },
        # V2 は .env も dev の値でよい。prod の設定と比べると正しい dev を赤くする。
        @{ Mode = "dev"; Env = @($devLine); Dev = @($devLine); Expect = $null },
        @{ Mode = "dev"; Env = @($devLine); Dev = @(); Expect = $null },
        @{ Mode = "dev"; Env = @($prodLine); Dev = @("REDIS_STREAM_KEY=x:custom"); Expect = $null },
        # 未設定は既定の本番へ向くので、prod では正しい。
        @{ Mode = "prod"; Env = @(); Dev = @(); Expect = $null },
        @{ Mode = "prod"; Env = @($prodLine); Dev = @(); Expect = $null },
        @{ Mode = "prod"; Env = @("REDIS_STREAM_KEY=x:custom"); Dev = @(); Expect = $null },
        @{ Mode = "prod"; Env = @("REDIS_STREAM_KEY="); Dev = @(); Expect = '空です' },
        @{ Mode = "prod"; Env = @('REDIS_STREAM_KEY="   "'); Dev = @(); Expect = '空です' },
        @{ Mode = "prod"; Env = @($devLine); Dev = @(); Expect = 'dev の aibyss:events-dev です' },
        @{ Mode = "prod"; Env = @("REDIS_STREAM_KEY=AIBYSS:EVENTS-DEV"); Dev = @(); Expect = 'dev の aibyss:events-dev です' },
        # prod は .env.dev を読まない。
        @{ Mode = "prod"; Env = @($prodLine); Dev = @("REDIS_STREAM_KEY="); Expect = $null },
        @{ Mode = "prod"; Env = @($prodLine); Dev = @($devLine); Expect = $null }
    )
    Invoke-WithShellStreamKey -Value $null -Body {
        foreach ($case in $cases) {
            $directory = New-StreamKeyServiceDir -EnvLines $case.Env -EnvDevLines $case.Dev
            $problem = Get-ServiceStreamKeyProblem -ServiceDir $directory -Mode $case.Mode
            $label = "$($case.Mode) .env=[$($case.Env -join ',')] .env.dev=[$($case.Dev -join ',')]"
            if ($null -eq $case.Expect) {
                Assert-Equal $null $problem "問題なしのはず: $label"
            } else {
                Assert-True $problem "問題になるはず: $label"
                Assert-Match $problem.Reason $case.Expect $label
            }
        }
    }
}

Invoke-TestCase "stream-key-problem-says-which-file-to-fix" {
    Invoke-WithShellStreamKey -Value $null -Body {
        $dev = Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @() -EnvDevLines @()) -Mode "dev"
        Assert-Match $dev.Reason 'run_dev\.ps1'
        Assert-Match ($dev.Detail -join " ") 'aibyss-nautilus-v2 の \.env\.dev に REDIS_STREAM_KEY=aibyss:events-dev を書いて'

        $prod = Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @("REDIS_STREAM_KEY=aibyss:events-dev") -EnvDevLines @()) -Mode "prod"
        Assert-Match $prod.Reason 'run_prod\.ps1'
        Assert-Match ($prod.Detail -join " ") 'aibyss-nautilus-v2 の \.env を REDIS_STREAM_KEY=aibyss:events へ直して'
    }
}

Invoke-TestCase "stream-key-problem-reads-the-shell-when-no-file-has-the-line" {
    # run スクリプトと同じ優先順。窓はこのシェルの環境を受け継ぐので、ファイルに行がなければシェルの値で動く。
    Invoke-WithShellStreamKey -Value "aibyss:events-dev" -Body {
        Assert-Equal $null (Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @() -EnvDevLines @()) -Mode "dev")
        $prod = Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @() -EnvDevLines @()) -Mode "prod"
        Assert-Match $prod.Reason 'dev の aibyss:events-dev です'
        Assert-Match ($prod.Detail -join " ") 'Remove-Item Env:REDIS_STREAM_KEY'
    }
    Invoke-WithShellStreamKey -Value "aibyss:events" -Body {
        # ファイルの値が勝つ。
        Assert-Equal $null (Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @() -EnvDevLines @("REDIS_STREAM_KEY=aibyss:events-dev")) -Mode "dev")
    }
}

Invoke-TestCase "stream-key-problem-leaves-a-missing-env-file-to-the-file-check" {
    # ないファイルの行を直す案内は役に立たない。「起動に要るファイルがありません」を本当の原因として出す。
    Invoke-WithShellStreamKey -Value "aibyss:events-dev" -Body {
        Assert-Equal $null (Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines $null -EnvDevLines @()) -Mode "prod")
    }
    Invoke-WithShellStreamKey -Value $null -Body {
        Assert-Equal $null (Get-ServiceStreamKeyProblem -ServiceDir (New-StreamKeyServiceDir -EnvLines @("REDIS_STREAM_KEY=aibyss:events") -EnvDevLines $null) -Mode "dev")
    }
}

# ─── 窓の引数 ─────────────────────────────────────────────────

function ConvertFrom-WindowArgument {
    <#
    .SYNOPSIS
        窓の引数の -EncodedCommand を、窓の pwsh が読むのと同じ形へ戻す。

    .PARAMETER Arguments
        Get-ServiceWindowArgument の結果。

    .OUTPUTS
        string
    #>
    param([string[]]$Arguments)
    $index = [array]::IndexOf($Arguments, "-EncodedCommand")
    Assert-True ($index -ge 0) "-EncodedCommand がありません: $($Arguments -join ' ')"
    return [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($Arguments[$index + 1]))
}

function Get-QuotedStringValue {
    <#
    .SYNOPSIS
        コマンドの文字列を構文解析し、シングルクォートの文字列の値を順に返す。

    .DESCRIPTION
        WHY: 文字列の比較だけだと、窓の pwsh が読んだときに壊れていても気づけない。実際の構文解析にかける。

    .PARAMETER Command
        コマンドの文字列。

    .OUTPUTS
        string の配列
    #>
    param([string]$Command)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseInput($Command, [ref]$tokens, [ref]$errors)
    Assert-Equal 0 @($errors).Count "構文エラー: $Command"
    return @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.StringConstantType -eq "SingleQuoted" }, $true) | ForEach-Object { $_.Value })
}

Invoke-TestCase "run-script-follows-the-mode" {
    Assert-Equal "run_dev.ps1" (Get-RunScriptName -Mode "dev")
    Assert-Equal "run_prod.ps1" (Get-RunScriptName -Mode "prod")
}

Invoke-TestCase "window-stays-open-with-the-title-and-the-script" {
    $arguments = @(Get-ServiceWindowArgument -WindowTitle "aibyss-c2-dev" -ScriptPath "C:\repos\c2\scripts\run_dev.ps1")
    # 窓の中のエラーを読めるよう、終わっても閉じない。
    Assert-True ($arguments -contains "-NoExit")
    Assert-True ($arguments -notcontains "-Command") "空白の連結で壊れる形に戻さない"
    Assert-Equal "Bypass" $arguments[[array]::IndexOf($arguments, "-ExecutionPolicy") + 1]

    $values = @(Get-QuotedStringValue -Command (ConvertFrom-WindowArgument -Arguments $arguments))
    Assert-Equal "aibyss-c2-dev" $values[0] "stop-services はこのタイトルで窓を見つける"
    Assert-Equal "C:\repos\c2\scripts\run_dev.ps1" $values[1]
}

Invoke-TestCase "window-survives-quotes-and-repeated-spaces" {
    foreach ($path in @(
        "C:\Users\it's\repos\run_dev.ps1",
        "C:\two  spaces\run_dev.ps1",
        "C:\日本語 の  パス\it's  both\run_prod.ps1",
        "C:\curly$([char]0x2019)quote\run_dev.ps1"
    )) {
        $arguments = @(Get-ServiceWindowArgument -WindowTitle "aibyss-v2-dev" -ScriptPath $path)
        $values = @(Get-QuotedStringValue -Command (ConvertFrom-WindowArgument -Arguments $arguments))
        Assert-Equal $path $values[1] "そのまま届く"
        # Start-Process は引数を空白でつなぐだけなので、どの引数にも空白を含めない。
        foreach ($argument in $arguments) {
            Assert-NotMatch $argument '\s' "空白を含む引数: $argument"
        }
    }
}

# ─── Invoke-VoicevoxStep ──────────────────────────────────────

$pinnedImage = "voicevox/voicevox_engine:cpu-0.26.0"
# WHY: 偽物は書式を見ずに決まった出力を返す。--format の全文で比べないと、書式を壊しても緑のまま。
#      --filter の値は cmd が ^ を消すので、\S+ で受ける。
$dockerImageFormat = '^ps -a --filter \S+ --format \{\{\.Image\}\}$'
$dockerPortsFormat = '^ps --format \{\{\.Names\}\}\\t\{\{\.Ports\}\}$'

Invoke-TestCase "voicevox-pinned-version-running-is-ok" {
    $server = Start-FakeHttpServer -Routes @{ "/version" = @{ Status = 200; Body = '"0.26.0"' } }
    $scenario = Use-FakeTools -Docker @(@{ match = $dockerImageFormat; stdout = "$pinnedImage`n" })
    $failures = New-FailureList
    Assert-Equal "running" (Invoke-VoicevoxStep -Config (New-TestConfig -VoicevoxPort $server.Port) -Failures $failures)
    Assert-Equal 0 $failures.Count
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker").Count "docker の状態を変えない"
}

Invoke-TestCase "voicevox-other-version-on-the-port-is-a-failure" {
    # ポートが開いていてもスキップせず、版を見る。
    $server = Start-FakeHttpServer -Routes @{ "/version" = @{ Status = 200; Body = '"0.20.0"' } }
    [void](Use-FakeTools -Docker @(@{ match = "^ps -a"; stdout = "" }))
    $failures = New-FailureList
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config (New-TestConfig -VoicevoxPort $server.Port) -Failures $failures)
    Assert-Match $failures[0].Reason '0\.20\.0'
}

Invoke-TestCase "voicevox-old-image-container-is-refused-before-start" {
    $scenario = Use-FakeTools -Docker @(@{ match = $dockerImageFormat; stdout = "voicevox/voicevox_engine:latest`n" })
    $failures = New-FailureList
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config (New-TestConfig) -Failures $failures)
    Assert-Match $failures[0].Reason 'latest'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker").Count "docker start しない"
}

Invoke-TestCase "voicevox-listening-without-version-is-a-failure" {
    $server = Start-FakeHttpServer -Routes @{}
    [void](Use-FakeTools -Docker @(@{ match = "^ps -a"; stdout = "" }))
    $failures = New-FailureList
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config (New-TestConfig -VoicevoxPort $server.Port) -Failures $failures -DryRun)
    Assert-Match $failures[0].Reason '/version'
}

Invoke-TestCase "voicevox-dry-run-changes-nothing" {
    $scenario = Use-FakeTools -Docker @(@{ match = "^ps -a"; stdout = "" })
    $failures = New-FailureList
    Assert-Equal "would-start" (Invoke-VoicevoxStep -Config (New-TestConfig) -Failures $failures -DryRun)
    Assert-Equal 0 $failures.Count
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^(run|start)' }).Count
}

Invoke-TestCase "voicevox-new-container-uses-loopback-and-the-pinned-image" {
    $scenario = Use-FakeTools -Docker @(
        @{ match = "^ps -a"; stdout = "" },
        @{ match = "^run"; exit = 1 }
    )
    $failures = New-FailureList
    $config = New-TestConfig
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config $config -Failures $failures)
    $run = @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^run' })[0]
    Assert-Match $run.joined "-p 127\.0\.0\.1:$($config.Ports.Voicevox):50021"
    Assert-Match $run.joined ([regex]::Escape($pinnedImage))
}

Invoke-TestCase "voicevox-run-without-an-answer-is-a-failure" {
    # docker run が成功しても、/version が答えなければ起動できたと言わない。
    $scenario = Use-FakeTools -Docker @(
        @{ match = "^ps -a"; stdout = "" },
        @{ match = "^run"; exit = 0 }
    )
    $failures = New-FailureList
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config (New-TestConfig) -Failures $failures)
    Assert-Match $failures[0].Reason '1 秒待っても /version に答えません'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^run' }).Count
}

Invoke-TestCase "voicevox-run-with-an-answer-is-started" {
    $server = Start-FakeHttpServer -Routes @{ "/version" = @{ Status = 200; Body = '"0.26.0"' } }
    $scenario = Use-FakeTools -Docker @(
        @{ match = "^ps -a"; stdout = "" },
        @{ match = "^run"; exit = 0 }
    )
    # 偽のサーバは最初から待ち受けているので、docker run の前の接続の確認だけ「閉じている」ことにする。
    function Test-TcpPort { param([string]$Address, [int]$Port, [int]$TimeoutMs) return $false }
    $failures = New-FailureList
    Assert-Equal "started" (Invoke-VoicevoxStep -Config (New-TestConfig -VoicevoxPort $server.Port) -Failures $failures)
    Assert-Equal 0 $failures.Count
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^run' }).Count
}

Invoke-TestCase "voicevox-existing-pinned-container-is-started-not-recreated" {
    $scenario = Use-FakeTools -Docker @(
        @{ match = "^ps -a"; stdout = "$pinnedImage`n" },
        @{ match = "^start aibyss-voicevox"; exit = 1 }
    )
    $failures = New-FailureList
    Assert-Equal "failed" (Invoke-VoicevoxStep -Config (New-TestConfig) -Failures $failures)
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^start' }).Count
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $scenario -Tool "docker" | Where-Object { $_.joined -match '^run' }).Count
}

# ─── Invoke-ExposureCheck ─────────────────────────────────────

Invoke-TestCase "exposure-loopback-only-passes" {
    $config = New-TestConfig
    $port = $config.Ports.Redis
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.1")
    [void](Use-FakeTools -Docker @(@{ match = $dockerPortsFormat; stdout = "redis`t127.0.0.1:$port->6379/tcp`n" }))
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $port = "Redis" } -RunningPorts @($port) -DockerPorts @($port)
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "exposure-reachable-from-lan-fails" {
    $config = New-TestConfig
    $port = $config.Ports.C2Dev
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.1")
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.2")
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $port = "C2 (dev)" } -RunningPorts @($port)
    Assert-Equal 1 $failures.Count
    Assert-Equal "C2 (dev)" $failures[0].Name
    Assert-Match $failures[0].Reason '127\.0\.0\.2'
}

Invoke-TestCase "exposure-running-port-unreachable-on-loopback-fails" {
    $config = New-TestConfig
    $port = $config.Ports.Redis
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $port = "Redis" } -RunningPorts @($port)
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason "127\.0\.0\.1:$port"
}

Invoke-TestCase "exposure-stopped-other-mode-port-is-not-required" {
    # dev のとき prod の C2 は動いていなくてよい。LAN へ出ていないことだけを確かめる。
    $config = New-TestConfig
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $config.Ports.C2Prod = "C2 (prod)" }
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "exposure-docker-publish-on-all-interfaces-fails" {
    $config = New-TestConfig
    $port = $config.Ports.Voicevox
    [void](Use-FakeTools -Docker @(@{ match = $dockerPortsFormat; stdout = "aibyss-voicevox`t0.0.0.0:$port->50021/tcp`n" }))
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $port = "VOICEVOX" } -DockerPorts @($port)
    Assert-Equal 1 $failures.Count
    Assert-Equal "VOICEVOX" $failures[0].Name
    Assert-Match $failures[0].Reason '0\.0\.0\.0'
}

Invoke-TestCase "exposure-unreadable-docker-ps-fails" {
    $config = New-TestConfig
    [void](Use-FakeTools -Docker @(@{ match = "^ps --format"; exit = 1 }))
    $failures = New-FailureList
    Invoke-ExposureCheck -Config $config -Failures $failures -GuardedPorts @{ $config.Ports.Redis = "Redis" } -DockerPorts @($config.Ports.Redis)
    Assert-Equal "Docker" $failures[0].Name
}

$env:PATH = $realPath
Complete-TestFile -ResultPath $ResultPath
