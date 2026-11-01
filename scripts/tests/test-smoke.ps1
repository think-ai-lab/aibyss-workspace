# smoke-real-e2e.ps1 / smoke-grounded-e2e.ps1 と判定の部品のテスト。
# C2 と V2 は偽の HTTP サーバ、uv は偽物で受ける。実サービスにも正史にも触らない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("health", "config", "smoke")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$script:RealSmoke = Join-Path $script:ScriptsDir "smoke-real-e2e.ps1"
$script:GroundedSmoke = Join-Path $script:ScriptsDir "smoke-grounded-e2e.ps1"
$script:CapturedEnv = @(
    "REDIS_STREAM_KEY", "L2_OBS_WS_URL", "L2_C2_URL", "L2_C2_URL_READONLY",
    "LANGSMITH_TRACING", "LANGSMITH_TRACING_V2", "LANGCHAIN_TRACING", "LANGCHAIN_TRACING_V2",
    "L2_USE_REAL_LLM", "L2_USE_REAL_STT", "L2_USE_REAL_TTS", "L2_ENABLE_RAG", "L2_DEBUG_LOG_DIR",
    "ANTHROPIC_BASE_URL", "ANTHROPIC_API_URL", "ANTHROPIC_AUTH_TOKEN",
    "OPENAI_BASE_URL", "OPENAI_API_BASE", "GOOGLE_GEMINI_BASE_URL"
)

function New-Event {
    <#
    .SYNOPSIS
        timeline の 1 件を作る。

    .PARAMETER Type
        イベントの type。

    .PARAMETER Index
        stream_idx。

    .PARAMETER EventId
        event_id。

    .PARAMETER Links
        links。

    .PARAMETER Payload
        payload。

    .OUTPUTS
        hashtable
    #>
    param([string]$Type, [int]$Index, [string]$EventId = "", [string[]]$Links = @(), [hashtable]$Payload = @{})
    $event = @{ type = $Type; stream_idx = $Index; event_id = $(if ($EventId) { $EventId } else { "$Type-$Index" }); payload = $Payload }
    if ($Links.Count -gt 0) {
        $event["links"] = $Links
    }
    return $event
}

function Get-GoodEvents {
    <#
    .SYNOPSIS
        正しい 1 往復の timeline を返す（補助イベントと、bubble 由来の hud.caption も含む）。

    .PARAMETER Payload
        llm.final の payload。

    .OUTPUTS
        hashtable の配列
    #>
    param([hashtable]$Payload = @{})
    return @(
        (New-Event "utterance.final" 0),
        (New-Event "bubble.update" 1 -EventId "bubble-1"),
        (New-Event "llm.final" 2 -Payload $Payload),
        (New-Event "tts.done" 3 -EventId "tts-1"),
        (New-Event "hud.caption" 4 -Links @("tts-1")),
        (New-Event "hud.caption" 5 -Links @("bubble-1")),
        (New-Event "character.status.update" 6)
    )
}

function ConvertTo-EventObjects {
    <#
    .SYNOPSIS
        hashtable の一覧を、C2 の応答を読んだときと同じ形へ変える。

    .PARAMETER Events
        New-Event の結果の一覧。

    .OUTPUTS
        PSCustomObject の配列
    #>
    param([hashtable[]]$Events)
    return @($Events | ForEach-Object { $_ | ConvertTo-Json -Depth 6 | ConvertFrom-Json })
}

function ConvertTo-TimelineBody {
    <#
    .SYNOPSIS
        /timeline の応答の本文を作る。

    .PARAMETER Events
        New-Event の結果の一覧。

    .OUTPUTS
        string
    #>
    param([hashtable[]]$Events)
    return @{ events = @($Events); total = @($Events).Count } | ConvertTo-Json -Depth 8
}

function New-SmokeFixture {
    <#
    .SYNOPSIS
        偽の L2 の置き場、C2、V2、uv を用意する。

    .PARAMETER Events
        C2 の /timeline が返すイベント。

    .PARAMETER C2HealthStatus
        C2 の /health の状態コード。

    .PARAMETER C2HealthBody
        C2 の /health の本文。

    .PARAMETER V2HealthStatus
        V2 の /health の状態コード。0 なら V2 を立てない。

    .PARAMETER V2HealthBody
        V2 の /health の本文。

    .PARAMETER UvRules
        uv の振る舞い。

    .PARAMETER EnvLines
        L2 の .env に書く行。

    .OUTPUTS
        PSCustomObject（Dir, L2Dir, C2Url, V2Url, Scenario, Environment）
    #>
    param(
        [hashtable[]]$Events = @(),
        [int]$C2HealthStatus = 200,
        [string]$C2HealthBody = '{"status":"ok","last_read_age_sec":0.5}',
        [int]$V2HealthStatus = 200,
        [string]$V2HealthBody = '{"status":"ok","ws_clients":{"total":0,"loopback":0,"lan":0}}',
        [hashtable[]]$UvRules = @(@{ match = "lab_lounge\.emitter"; exit = 0 }),
        [string[]]$EnvLines = @()
    )

    $sandbox = New-TestSandbox
    $l2Dir = Join-Path $sandbox "aibyss-lab-lounge"
    New-Item -ItemType Directory -Force -Path $l2Dir | Out-Null
    if ($EnvLines.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $l2Dir ".env") -Value $EnvLines -Encoding UTF8
    }

    $c2 = Start-FakeHttpServer -Routes @{
        "/health"   = @{ Status = $C2HealthStatus; Body = $C2HealthBody }
        "/timeline" = @{ Status = 200; Body = (ConvertTo-TimelineBody -Events $Events) }
    }
    if ($V2HealthStatus -gt 0) {
        $v2Url = (Start-FakeHttpServer -Routes @{ "/health" = @{ Status = $V2HealthStatus; Body = $V2HealthBody } }).Url
    } else {
        $v2Url = "http://127.0.0.1:$(Get-FreeTcpPort)"
    }

    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ uv = $UvRules } -CaptureEnv $script:CapturedEnv
    $environment = Get-FakeToolEnvironment -Scenario $scenario
    # 継承した環境がテストの結果を変えないよう、API キーは既定で外す。
    $environment["OPENAI_API_KEY"] = $null
    return [pscustomobject]@{ Dir = $sandbox; L2Dir = $l2Dir; C2Url = $c2.Url; V2Url = $v2Url; Scenario = $scenario; Environment = $environment }
}

function Invoke-RealSmoke {
    <#
    .SYNOPSIS
        偽の環境で smoke-real-e2e.ps1 を流す。

    .PARAMETER Fixture
        New-SmokeFixture の結果。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text）
    #>
    param($Fixture, [string[]]$Arguments = @())
    $allArguments = @("-L2Dir", $Fixture.L2Dir, "-C2Url", $Fixture.C2Url, "-V2Url", $Fixture.V2Url, "-TimelineTimeoutSec", "1") + $Arguments
    $result = Invoke-ChildScript -ScriptPath $script:RealSmoke -Arguments $allArguments -Environment $Fixture.Environment
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)" }
}

function Get-ParamDefault {
    <#
    .SYNOPSIS
        スクリプトの param の既定値を、実行せずに読む。

    .PARAMETER Path
        スクリプトのパス。

    .PARAMETER Name
        パラメータ名。

    .OUTPUTS
        既定値の文字列
    #>
    param([string]$Path, [string]$Name)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    $parameter = $ast.ParamBlock.Parameters | Where-Object { $_.Name.VariablePath.UserPath -eq $Name }
    return $parameter.DefaultValue.Value
}

# ─── 判定の部品 ───────────────────────────────────────────────

Invoke-TestCase "timeline-good-round-trip-passes" {
    $problems = @(Test-SmokeTimeline -Events (ConvertTo-EventObjects (Get-GoodEvents)) -V2Running $true)
    Assert-Equal 0 $problems.Count ($problems -join " / ")
}

Invoke-TestCase "timeline-does-not-count-the-total" {
    # 補助イベントが増えても、芯のイベントが揃っていれば通る。
    $events = @(Get-GoodEvents) + @((New-Event "dispatcher.queue.update" 7), (New-Event "bubble.update" 8), (New-Event "bubble.update" 9))
    Assert-Equal 0 @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $true).Count
}

Invoke-TestCase "timeline-missing-core-event-fails" {
    foreach ($type in @("utterance.final", "llm.final", "tts.done")) {
        $events = @(Get-GoodEvents | Where-Object { $_["type"] -ne $type })
        # stream_idx の欠番を別の問題として拾わないよう、振り直す。
        for ($i = 0; $i -lt $events.Count; $i++) { $events[$i]["stream_idx"] = $i }
        $problems = @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $false)
        Assert-Match ($problems -join " / ") ([regex]::Escape($type))
    }
}

Invoke-TestCase "timeline-duplicate-core-event-fails" {
    $events = @(Get-GoodEvents) + @(New-Event "tts.done" 7 -EventId "tts-2")
    $problems = @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $false)
    Assert-Match ($problems -join " / ") 'tts\.done が 2 件'
}

Invoke-TestCase "timeline-hud-caption-from-bubble-does-not-count" {
    $events = @(
        (New-Event "utterance.final" 0),
        (New-Event "llm.final" 1),
        (New-Event "tts.done" 2 -EventId "tts-1"),
        (New-Event "hud.caption" 3 -Links @("bubble-1"))
    )
    $problems = @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $true)
    Assert-Match ($problems -join " / ") 'hud\.caption が 0 件'
}

Invoke-TestCase "timeline-two-captions-for-one-tts-fails" {
    $events = @(Get-GoodEvents) + @(New-Event "hud.caption" 7 -Links @("tts-1"))
    $problems = @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $true)
    Assert-Match ($problems -join " / ") 'hud\.caption が 2 件'
}

Invoke-TestCase "timeline-caption-is-ignored-without-v2" {
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    Assert-Equal 0 @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $false).Count
    Assert-Equal 1 @(Test-SmokeTimeline -Events (ConvertTo-EventObjects $events) -V2Running $true).Count
}

Invoke-TestCase "timeline-stream-idx-must-be-sequential-from-zero" {
    $gap = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 3))
    Assert-Match (@(Test-SmokeTimeline -Events (ConvertTo-EventObjects $gap)) -join " ") 'stream_idx'

    $late = @((New-Event "utterance.final" 1), (New-Event "llm.final" 2), (New-Event "tts.done" 3))
    Assert-Match (@(Test-SmokeTimeline -Events (ConvertTo-EventObjects $late)) -join " ") 'stream_idx'

    $duplicate = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 1))
    Assert-Match (@(Test-SmokeTimeline -Events (ConvertTo-EventObjects $duplicate)) -join " ") 'stream_idx'
}

Invoke-TestCase "timeline-empty-fails" {
    Assert-Equal 3 @(Test-SmokeTimeline -Events @() -V2Running $false).Count
}

Invoke-TestCase "target-dev-is-allowed" {
    Assert-Equal $null (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:8101" -StreamKey "aibyss:events-dev")
}

Invoke-TestCase "target-prod-needs-allow-prod" {
    Assert-Match (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:8100" -StreamKey "aibyss:events") 'AllowProd'
    Assert-Equal $null (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:8100" -StreamKey "aibyss:events" -AllowProd)
    Assert-Match (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:9000" -StreamKey "aibyss:events") 'AllowProd'
}

Invoke-TestCase "target-mismatch-is-refused-even-with-allow-prod" {
    Assert-Match (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:8100" -StreamKey "aibyss:events-dev" -AllowProd) '食い違'
    Assert-Match (Get-SmokeTargetRefusal -C2Url "http://127.0.0.1:8101" -StreamKey "aibyss:events" -AllowProd) '食い違'
}

Invoke-TestCase "scoped-environment-restores-values-and-absence" {
    $env:AIBYSS_SCOPED_SET = "before"
    $env:AIBYSS_SCOPED_REMOVE = "before"
    try {
        $saved = Set-ScopedEnvironment -Variables @{ AIBYSS_SCOPED_SET = "during"; AIBYSS_SCOPED_REMOVE = $null; AIBYSS_SCOPED_NEW = "new"; AIBYSS_SCOPED_EMPTY = "" }
        Assert-Equal "during" $env:AIBYSS_SCOPED_SET
        Assert-Equal $null $env:AIBYSS_SCOPED_REMOVE
        Assert-Equal "new" $env:AIBYSS_SCOPED_NEW
        # 空文字のまま残ること（消えると load_dotenv が .env の値を戻す）。
        Assert-True (Test-Path "env:AIBYSS_SCOPED_EMPTY") "空文字の変数が残る"
        Restore-ScopedEnvironment -Saved $saved
        Assert-Equal "before" $env:AIBYSS_SCOPED_SET
        Assert-Equal "before" $env:AIBYSS_SCOPED_REMOVE
        Assert-False (Test-Path "env:AIBYSS_SCOPED_NEW")
        Assert-False (Test-Path "env:AIBYSS_SCOPED_EMPTY")
    } finally {
        $env:AIBYSS_SCOPED_SET = $null
        $env:AIBYSS_SCOPED_REMOVE = $null
    }
}

Invoke-TestCase "base-environment-covers-the-isolation" {
    $environment = Get-SmokeBaseEnvironment -C2Url "http://127.0.0.1:8101" -StreamKey "aibyss:events-dev"
    Assert-Equal "aibyss:events-dev" $environment["REDIS_STREAM_KEY"]
    Assert-True ($environment.ContainsKey("L2_OBS_WS_URL") -and $environment["L2_OBS_WS_URL"] -eq "") "OBS は空文字"
    Assert-Equal "false" $environment["LANGSMITH_TRACING"]
    foreach ($name in @("ANTHROPIC_BASE_URL", "ANTHROPIC_API_URL", "ANTHROPIC_AUTH_TOKEN", "OPENAI_BASE_URL", "OPENAI_API_BASE", "GOOGLE_GEMINI_BASE_URL")) {
        Assert-True ($environment.ContainsKey($name) -and $null -eq $environment[$name]) "$name を外す"
    }
}

# ─── smoke-real-e2e.ps1 全体 ──────────────────────────────────

Invoke-TestCase "real-defaults-point-at-dev" {
    Assert-Equal "http://127.0.0.1:8101" (Get-ParamDefault -Path $script:RealSmoke -Name "C2Url")
    Assert-Equal "aibyss:events-dev" (Get-ParamDefault -Path $script:RealSmoke -Name "StreamKey")
}

Invoke-TestCase "real-good-run-passes-and-isolates-the-emitter" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text

    $calls = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")
    Assert-Equal 1 $calls.Count
    Assert-Match $calls[0].joined '^run --frozen --all-extras python -m lab_lounge\.emitter '
    Assert-Match $calls[0].joined '--stream-id smoke-'
    Assert-Equal (Resolve-Path -LiteralPath $fixture.L2Dir).Path $calls[0].cwd

    $environment = $calls[0].env
    Assert-Equal "aibyss:events-dev" $environment.REDIS_STREAM_KEY
    Assert-True ($null -ne $environment.L2_OBS_WS_URL -and $environment.L2_OBS_WS_URL -eq "") "OBS は空文字で渡す（消すと load_dotenv が戻す）"
    Assert-Equal "false" $environment.LANGSMITH_TRACING
    Assert-Equal "false" $environment.L2_USE_REAL_LLM
    Assert-Equal "false" $environment.L2_USE_REAL_STT
    Assert-Equal "false" $environment.L2_USE_REAL_TTS
    Assert-Equal $fixture.C2Url $environment.L2_C2_URL
}

Invoke-TestCase "real-removes-inherited-llm-endpoints-from-the-emitter" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    foreach ($name in @("ANTHROPIC_BASE_URL", "OPENAI_BASE_URL", "GOOGLE_GEMINI_BASE_URL")) {
        $fixture.Environment[$name] = "http://192.0.2.1:9"
    }
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    $environment = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")[0].env
    Assert-Equal $null $environment.ANTHROPIC_BASE_URL
    Assert-Equal $null $environment.OPENAI_BASE_URL
    Assert-Equal $null $environment.GOOGLE_GEMINI_BASE_URL
}

Invoke-TestCase "real-prod-c2-is-refused-without-allow-prod" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $result = Invoke-ChildScript -ScriptPath $script:RealSmoke -Arguments @("-L2Dir", $fixture.L2Dir, "-C2Url", "http://127.0.0.1:8100", "-StreamKey", "aibyss:events") -Environment $fixture.Environment
    Assert-Equal 2 $result.ExitCode
    Assert-Match $result.StdOut 'AllowProd'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "何も流さない"
}

Invoke-TestCase "real-prod-stream-is-refused-without-allow-prod" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $run = Invoke-RealSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events")
    Assert-Equal 2 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "何も流さない"
}

Invoke-TestCase "real-allow-prod-reaches-the-prod-stream" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $run = Invoke-RealSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events", "-AllowProd")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal "aibyss:events" @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")[0].env.REDIS_STREAM_KEY
}

Invoke-TestCase "real-c2-not-ok-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthStatus 503 -C2HealthBody '{"status":"degraded","reason":"consumer_stopped","last_read_age_sec":null}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'consumer_stopped'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-c2-without-health-fails-before-emitting" {
    # /docs だけ答える古い C2 で通らないこと。
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthStatus 404 -C2HealthBody '{"detail":"Not Found"}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-v2-degraded-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthStatus 503 -V2HealthBody '{"status":"degraded","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-v2-running-requires-the-caption" {
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'hud\.caption が 0 件'
}

Invoke-TestCase "real-v2-absent-does-not-require-the-caption" {
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events -V2HealthStatus 0
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'hud\.caption は判定しません'
}

Invoke-TestCase "real-emitter-failure-fails-the-smoke" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -UvRules @(@{ match = "lab_lounge\.emitter"; exit = 3; stderr = "boom" })
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'exit 3'
}

Invoke-TestCase "real-emitter-logs-on-stderr-do-not-fail" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -UvRules @(@{ match = "lab_lounge\.emitter"; exit = 0; stdout = "published`n"; stderr = "INFO logging on stderr`n" })
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
}

Invoke-TestCase "real-mode-needs-a-key-and-uses-the-audio-file" {
    $missing = New-SmokeFixture -Events (Get-GoodEvents)
    $refused = Invoke-RealSmoke -Fixture $missing -Arguments @("-Mode", "real")
    Assert-Equal 1 $refused.ExitCode $refused.Text
    Assert-Match $refused.Text 'OPENAI_API_KEY'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $missing.Scenario).Count

    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -EnvLines @("OPENAI_API_KEY=dummy-for-test")
    $samples = Join-Path $fixture.L2Dir "samples"
    New-Item -ItemType Directory -Force -Path $samples | Out-Null
    Set-Content -LiteralPath (Join-Path $samples "smoke_test.wav") -Value "fake" -Encoding UTF8
    $run = Invoke-RealSmoke -Fixture $fixture -Arguments @("-Mode", "real")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text 'dummy-for-test' "鍵の値を出さない"
    $call = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")[0]
    Assert-Match $call.joined '--audio-file .*smoke_test\.wav'
    Assert-Equal "true" $call.env.L2_USE_REAL_LLM
    Assert-Equal "true" $call.env.L2_USE_REAL_STT
    Assert-Equal "true" $call.env.L2_USE_REAL_TTS
}

function Invoke-SameShellRun {
    <#
    .SYNOPSIS
        同じプロセスの中でスクリプトを & で流し、終わったあとの環境を返す。

    .DESCRIPTION
        スクリプトを呼んだシェルに変更が残らないことを確かめるため。

    .PARAMETER Fixture
        New-SmokeFixture の結果。

    .PARAMETER ScriptPath
        流すスクリプト。

    .OUTPUTS
        PSCustomObject（code と、環境変数の値）
    #>
    param($Fixture, [string]$ScriptPath)

    $resultPath = Join-Path $Fixture.Dir "after.json"
    $wrapperPath = Join-Path $Fixture.Dir "wrapper.ps1"
    $names = "'L2_USE_REAL_LLM','L2_USE_REAL_STT','L2_USE_REAL_TTS','L2_OBS_WS_URL','REDIS_STREAM_KEY','ANTHROPIC_BASE_URL','LANGSMITH_TRACING','L2_C2_URL','L2_ENABLE_RAG','L2_DEBUG_ARTIFACTS'"
    $wrapper = @"
`$env:L2_USE_REAL_LLM = 'shell-llm'
`$env:L2_OBS_WS_URL = 'ws://192.0.2.1:4455'
`$env:REDIS_STREAM_KEY = 'shell-stream'
`$env:ANTHROPIC_BASE_URL = 'http://192.0.2.1:9'
`$env:LANGSMITH_TRACING = 'true'
`$env:L2_USE_REAL_TTS = `$null
Set-Location -LiteralPath '$($Fixture.Dir)'
& '$ScriptPath' -L2Dir '$($Fixture.L2Dir)' -C2Url '$($Fixture.C2Url)' -V2Url '$($Fixture.V2Url)' -TimelineTimeoutSec 1
`$code = `$LASTEXITCODE
`$after = [ordered]@{ code = `$code; cwd = (Get-Location).Path }
foreach (`$name in @($names)) { `$after[`$name] = [Environment]::GetEnvironmentVariable(`$name) }
`$after | ConvertTo-Json | Set-Content -LiteralPath '$resultPath' -Encoding UTF8
exit 0
"@
    Set-Content -LiteralPath $wrapperPath -Value $wrapper -Encoding UTF8
    [void](Invoke-ChildScript -ScriptPath $wrapperPath -Environment $Fixture.Environment)
    return Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

function Assert-ShellUnchanged {
    <#
    .SYNOPSIS
        Invoke-SameShellRun の結果で、シェルの環境が元のままであることを確かめる。

    .PARAMETER After
        Invoke-SameShellRun の結果。
    #>
    param($After)
    Assert-Equal "shell-llm" $After.L2_USE_REAL_LLM
    Assert-Equal "ws://192.0.2.1:4455" $After.L2_OBS_WS_URL
    Assert-Equal "shell-stream" $After.REDIS_STREAM_KEY
    Assert-Equal "http://192.0.2.1:9" $After.ANTHROPIC_BASE_URL
    Assert-Equal "true" $After.LANGSMITH_TRACING
    Assert-Equal $null $After.L2_USE_REAL_TTS "もともとなかった変数は残さない"
    Assert-Equal $null $After.L2_C2_URL "もともとなかった変数は残さない"
}

Invoke-TestCase "real-restores-the-shell-after-success" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $after = Invoke-SameShellRun -Fixture $fixture -ScriptPath $script:RealSmoke
    Assert-Equal 0 $after.code
    Assert-ShellUnchanged -After $after
    Assert-Equal (Resolve-Path -LiteralPath $fixture.Dir).Path $after.cwd "作業ディレクトリも戻す"
}

Invoke-TestCase "real-restores-the-shell-after-failure" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -UvRules @(@{ match = "lab_lounge\.emitter"; exit = 5 })
    $after = Invoke-SameShellRun -Fixture $fixture -ScriptPath $script:RealSmoke
    Assert-Equal 1 $after.code
    Assert-ShellUnchanged -After $after
    Assert-Equal (Resolve-Path -LiteralPath $fixture.Dir).Path $after.cwd
}

# ─── smoke-grounded-e2e.ps1 全体 ──────────────────────────────

$script:OffPayload = @{ rag_used = $false; answer_mode = "fallback" }
$script:OnPayload = @{ rag_used = $true; answer_mode = "grounded"; retrieval_latency_ms = 12; retrieved_doc_count = 2; retrieved_doc_ids = @("a", "b") }

function New-GroundedFixture {
    <#
    .SYNOPSIS
        Grounded の smoke の偽の環境を用意する。

    .PARAMETER OnPayload
        RAG on の llm.final の payload。

    .PARAMETER Artifacts
        偽のエミッタが書く debug artifacts の名前。

    .OUTPUTS
        PSCustomObject（Dir, L2Dir, C2Url, V2Url, Scenario, Environment）
    #>
    param(
        [hashtable]$OnPayload = $script:OnPayload,
        [string[]]$Artifacts = @("stt_output.json", "llm_prompt.txt", "llm_response.txt")
    )

    $files = @(foreach ($name in $Artifacts) { @{ dir_env = "L2_DEBUG_LOG_DIR"; name = $name; content = "{}" } })
    $files += @{ dir_env = "L2_DEBUG_LOG_DIR"; name = "retrieval.json"; content = '{"rag_enabled":true,"results":[{"doc_id":"a"}]}' }
    $fixture = New-SmokeFixture -UvRules @(@{ match = "lab_lounge\.emitter"; exit = 0; write_files = $files }) -EnvLines @("OPENAI_API_KEY=dummy-for-test")

    # debug artifacts の一時ディレクトリも、テストの置き場の中へ入れる。
    $tempDir = Join-Path $fixture.Dir "temp"
    New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    $fixture.Environment["TEMP"] = $tempDir
    $fixture.Environment["TMP"] = $tempDir

    $index = Join-Path (Join-Path $fixture.L2Dir "data") "index"
    New-Item -ItemType Directory -Force -Path $index | Out-Null
    foreach ($name in @("chunks.json", "embeddings.npy")) {
        Set-Content -LiteralPath (Join-Path $index $name) -Value "x" -Encoding UTF8
    }

    # stream_id で RAG off と on の応答を分ける。
    $c2 = Start-FakeHttpServer -Routes @{
        "/health"   = @{ Status = 200; Body = '{"status":"ok","last_read_age_sec":0.5}' }
        "/timeline" = @(
            @{ Query = "grounded-off"; Status = 200; Body = (ConvertTo-TimelineBody -Events (Get-GoodEvents -Payload $script:OffPayload)) },
            @{ Query = "grounded-on"; Status = 200; Body = (ConvertTo-TimelineBody -Events (Get-GoodEvents -Payload $OnPayload)) }
        )
    }
    $fixture.C2Url = $c2.Url
    return $fixture
}

function Invoke-GroundedSmoke {
    <#
    .SYNOPSIS
        偽の環境で smoke-grounded-e2e.ps1 を流す。

    .PARAMETER Fixture
        New-GroundedFixture の結果。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text）
    #>
    param($Fixture, [string[]]$Arguments = @())
    $allArguments = @("-L2Dir", $Fixture.L2Dir, "-C2Url", $Fixture.C2Url, "-V2Url", $Fixture.V2Url, "-TimelineTimeoutSec", "1") + $Arguments
    $result = Invoke-ChildScript -ScriptPath $script:GroundedSmoke -Arguments $allArguments -Environment $Fixture.Environment
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)" }
}

Invoke-TestCase "grounded-defaults-point-at-dev" {
    Assert-Equal "http://127.0.0.1:8101" (Get-ParamDefault -Path $script:GroundedSmoke -Name "C2Url")
    Assert-Equal "aibyss:events-dev" (Get-ParamDefault -Path $script:GroundedSmoke -Name "StreamKey")
}

Invoke-TestCase "grounded-good-run-passes-and-isolates-the-emitter" {
    $fixture = New-GroundedFixture
    $run = Invoke-GroundedSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text 'dummy-for-test' "鍵の値を出さない"

    $calls = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")
    Assert-Equal 2 $calls.Count "RAG off と on の 2 回"
    foreach ($call in $calls) {
        Assert-Match $call.joined '^run --frozen --all-extras python -m lab_lounge\.emitter '
        Assert-Equal "aibyss:events-dev" $call.env.REDIS_STREAM_KEY
        Assert-True ($null -ne $call.env.L2_OBS_WS_URL -and $call.env.L2_OBS_WS_URL -eq "") "OBS は空文字で渡す"
        Assert-Equal "false" $call.env.LANGSMITH_TRACING
        Assert-Equal "true" $call.env.L2_USE_REAL_LLM
    }
    Assert-Equal "false" $calls[0].env.L2_ENABLE_RAG
    Assert-Equal "true" $calls[1].env.L2_ENABLE_RAG

    # プロンプトを含むので L2 の作業ツリーへ置かない。PASS なら残さない。
    $l2Root = (Resolve-Path -LiteralPath $fixture.L2Dir).Path
    Assert-False ($calls[0].env.L2_DEBUG_LOG_DIR.StartsWith($l2Root)) "L2 の中へ書かない"
    Assert-False (Test-Path -LiteralPath $calls[0].env.L2_DEBUG_LOG_DIR) "PASS なら消す"
}

Invoke-TestCase "grounded-prod-is-refused-without-allow-prod" {
    $fixture = New-GroundedFixture
    $run = Invoke-GroundedSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events")
    Assert-Equal 2 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "何も流さない"
}

Invoke-TestCase "grounded-rag-not-used-fails" {
    $fixture = New-GroundedFixture -OnPayload @{ rag_used = $false; answer_mode = "fallback"; retrieved_doc_count = 0 }
    $run = Invoke-GroundedSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'G-E2E-3'
    Assert-Match $run.Text 'G-E2E-4'
}

Invoke-TestCase "grounded-stale-artifacts-do-not-pass" {
    # 前回の実行の成果物が logs/ に残っていても、今回書かれなければ失敗にする。
    $fixture = New-GroundedFixture -Artifacts @("llm_prompt.txt")
    $logs = Join-Path $fixture.L2Dir "logs"
    New-Item -ItemType Directory -Force -Path $logs | Out-Null
    foreach ($name in @("stt_output.json", "llm_response.txt")) {
        Set-Content -LiteralPath (Join-Path $logs $name) -Value "stale" -Encoding UTF8
    }
    $run = Invoke-GroundedSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'stt_output\.json が見つかりません'
    # 調査できるように、失敗のときは残して場所を出す。
    $call = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")[0]
    Assert-True (Test-Path -LiteralPath $call.env.L2_DEBUG_LOG_DIR) "FAIL なら残す"
    Assert-Match $run.Text 'debug artifacts: '
}

Invoke-TestCase "grounded-restores-the-shell" {
    $fixture = New-GroundedFixture
    $after = Invoke-SameShellRun -Fixture $fixture -ScriptPath $script:GroundedSmoke
    Assert-Equal 0 $after.code
    Assert-ShellUnchanged -After $after
    Assert-Equal $null $after.L2_ENABLE_RAG
    Assert-Equal $null $after.L2_DEBUG_ARTIFACTS
    Assert-Equal (Resolve-Path -LiteralPath $fixture.Dir).Path $after.cwd
}

Complete-TestFile -ResultPath $ResultPath
