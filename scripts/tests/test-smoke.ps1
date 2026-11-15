# smoke-real-e2e.ps1 / smoke-grounded-e2e.ps1 と判定の部品のテスト。
# C2 と V2 は偽の HTTP サーバ、uv は偽物で受ける。実サービスにも正史にも触らない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("health", "config", "smoke")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

# 手元のシェルの設定が、設定の読み取りのテストに混ざらないようにする（このテストのプロセスの中だけ）。
foreach ($name in @("V2_HUD_HOST", "V2_HUD_PORT", "C2_API_PORT", "REDIS_STREAM_KEY")) {
    Remove-Item -LiteralPath "Env:\$name" -ErrorAction SilentlyContinue
}

$script:RealSmoke = Join-Path $script:ScriptsDir "smoke-real-e2e.ps1"
$script:GroundedSmoke = Join-Path $script:ScriptsDir "smoke-grounded-e2e.ps1"
$script:CapturedEnv = @(
    "REDIS_STREAM_KEY", "L2_OBS_WS_URL", "L2_C2_URL", "L2_C2_URL_READONLY",
    "LANGSMITH_TRACING", "LANGSMITH_TRACING_V2", "LANGCHAIN_TRACING", "LANGCHAIN_TRACING_V2",
    "L2_USE_REAL_LLM", "L2_USE_REAL_STT", "L2_USE_REAL_TTS",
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

    .OUTPUTS
        hashtable
    #>
    param([string]$Type, [int]$Index, [string]$EventId = "", [string[]]$Links = @())
    $event = @{ type = $Type; stream_idx = $Index; event_id = $(if ($EventId) { $EventId } else { "$Type-$Index" }); payload = @{} }
    if ($Links.Count -gt 0) {
        $event["links"] = $Links
    }
    return $event
}

function Get-GoodEvents {
    <#
    .SYNOPSIS
        正しい 1 往復の timeline を返す（補助イベントと、bubble 由来の hud.caption も含む）。

    .OUTPUTS
        hashtable の配列
    #>
    return @(
        (New-Event "utterance.final" 0),
        (New-Event "bubble.update" 1 -EventId "bubble-1"),
        (New-Event "llm.final" 2),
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

    .PARAMETER StreamKey
        C2 と V2 の /health が既定の本文で答えるストリーム。

    .PARAMETER C2HealthStatus
        C2 の /health の状態コード。

    .PARAMETER C2HealthBody
        C2 の /health の本文。空なら StreamKey を読む正常な応答。

    .PARAMETER V2HealthStatus
        V2 の /health の状態コード。0 なら V2 を立てない。

    .PARAMETER V2HealthBody
        V2 の /health の本文。空なら StreamKey を読む正常な応答。

    .PARAMETER UvRules
        uv の振る舞い。

    .PARAMETER EnvLines
        L2 の .env に書く行。

    .OUTPUTS
        PSCustomObject（Dir, L2Dir, C2Url, V2Url, Scenario, Environment）
    #>
    param(
        [hashtable[]]$Events = @(),
        [string]$StreamKey = "aibyss:events-dev",
        [int]$C2HealthStatus = 200,
        [string]$C2HealthBody = "",
        [int]$V2HealthStatus = 200,
        [string]$V2HealthBody = "",
        [hashtable[]]$UvRules = @(@{ match = "lab_lounge\.emitter"; exit = 0 }),
        [string[]]$EnvLines = @()
    )

    if (-not $C2HealthBody) {
        $C2HealthBody = '{"status":"ok","stream":"' + $StreamKey + '","last_read_age_sec":0.5}'
    }
    if (-not $V2HealthBody) {
        $V2HealthBody = '{"status":"ok","stream":"' + $StreamKey + '","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    }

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

    .PARAMETER TimelineTimeoutSec
        タイムラインが揃うのを待つ上限。

    .OUTPUTS
        PSCustomObject（ExitCode, Text）
    #>
    param($Fixture, [string[]]$Arguments = @(), [int]$TimelineTimeoutSec = 1)
    $allArguments = @("-L2Dir", $Fixture.L2Dir, "-C2Url", $Fixture.C2Url, "-V2Url", $Fixture.V2Url, "-TimelineTimeoutSec", "$TimelineTimeoutSec") + $Arguments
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

function Get-ScriptCommandName {
    <#
    .SYNOPSIS
        スクリプトが呼んでいるコマンドの名前を、実行せずに読む。

    .PARAMETER Path
        スクリプトのパス。

    .OUTPUTS
        string の配列
    #>
    param([string]$Path)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
    return @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true) | ForEach-Object { $_.GetCommandName() })
}

function Set-V2EnvFile {
    <#
    .SYNOPSIS
        偽のリポの並びの中へ、V2 の .env と .env.dev を置く。

    .PARAMETER RepoRoot
        リポが並ぶディレクトリ。

    .PARAMETER V2Env
        .env の行。

    .PARAMETER V2EnvDev
        .env.dev の行。
    #>
    param([string]$RepoRoot, [string[]]$V2Env = @(), [string[]]$V2EnvDev = @())
    $v2Dir = Join-Path $RepoRoot "aibyss-nautilus-v2"
    New-Item -ItemType Directory -Force -Path $v2Dir | Out-Null
    if ($V2Env.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $v2Dir ".env") -Value $V2Env -Encoding UTF8
    }
    if ($V2EnvDev.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $v2Dir ".env.dev") -Value $V2EnvDev -Encoding UTF8
    }
}

function New-V2Config {
    <#
    .SYNOPSIS
        V2 の .env を置いた偽のリポの並びから、Get-SuiteConfig の結果を作る。

    .DESCRIPTION
        repo_root を差し替えるので、手元の実の .env は読まない。

    .PARAMETER V2Env
        .env の行。

    .PARAMETER V2EnvDev
        .env.dev の行。

    .OUTPUTS
        Get-SuiteConfig の結果
    #>
    param([string[]]$V2Env = @(), [string[]]$V2EnvDev = @())
    $sandbox = New-TestSandbox
    Set-V2EnvFile -RepoRoot $sandbox -V2Env $V2Env -V2EnvDev $V2EnvDev
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    return Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath
}

function New-SmokeScriptCopy {
    <#
    .SYNOPSIS
        リポの並びごと smoke-real-e2e.ps1 を写し、-V2Url を省略したときに読む V2 の .env を置く。

    .DESCRIPTION
        WHY: -V2Url を省略すると、スクリプトの場所から見た V2 の .env を読む。実物のまま流すと手元の .env を読み、
        実の V2 へ接続してしまう。設定の読み取りや決め方が壊れても実の 3200 へ行かないよう、写しに残る 3200 は
        押さえた閉じたポートへ書き換える。

    .PARAMETER V2Env
        V2 の .env の行。

    .PARAMETER V2EnvDev
        V2 の .env.dev の行。

    .OUTPUTS
        PSCustomObject（Script）
    #>
    param([string[]]$V2Env = @(), [string[]]$V2EnvDev = @())

    $sandbox = New-TestSandbox
    $scriptsDir = Join-Path (Join-Path $sandbox "aibyss-workspace") "scripts"
    $libDir = Join-Path $scriptsDir "lib"
    New-Item -ItemType Directory -Force -Path $libDir | Out-Null
    Get-ChildItem -LiteralPath (Join-Path $script:ScriptsDir "lib") -File -Filter "*.ps1" | Copy-Item -Destination $libDir
    Set-V2EnvFile -RepoRoot $sandbox -V2Env $V2Env -V2EnvDev $V2EnvDev

    $closedPort = New-ReservedTcpPort
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $copyPath = Join-Path $scriptsDir "smoke-real-e2e.ps1"
    $smokeText = [System.IO.File]::ReadAllText($script:RealSmoke) -replace '127\.0\.0\.1:3200', "127.0.0.1:$closedPort"
    [System.IO.File]::WriteAllText($copyPath, $smokeText, $utf8)

    $configPath = Join-Path $libDir "config.ps1"
    $configText = [System.IO.File]::ReadAllText($configPath)
    $defaultPorts = 'V2Dev = 3200; V2Prod = 3200'
    if ($configText -notmatch $defaultPorts) {
        throw "写しの書き換えの対象が見つかりません: $defaultPorts"
    }
    [System.IO.File]::WriteAllText($configPath, ($configText -replace $defaultPorts, "V2Dev = $closedPort; V2Prod = $closedPort"), $utf8)
    return [pscustomobject]@{ Script = $copyPath }
}

function Invoke-SmokeCopy {
    <#
    .SYNOPSIS
        New-SmokeScriptCopy の写しを、-V2Url を渡さずに流す。

    .PARAMETER Copy
        New-SmokeScriptCopy の結果。

    .PARAMETER Fixture
        New-SmokeFixture の結果（L2 の置き場、C2、uv を使う）。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text）
    #>
    param($Copy, $Fixture, [string[]]$Arguments = @())
    $allArguments = @("-L2Dir", $Fixture.L2Dir, "-C2Url", $Fixture.C2Url, "-TimelineTimeoutSec", "1") + $Arguments
    $result = Invoke-ChildScript -ScriptPath $Copy.Script -Arguments $allArguments -Environment $Fixture.Environment
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)" }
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

Invoke-TestCase "v2-url-reads-unset-and-all-interfaces-as-loopback" {
    foreach ($lines in @(
        @("V2_HUD_PORT=13201"),
        @("V2_HUD_HOST=", "V2_HUD_PORT=13201"),
        @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=13201"),
        @("V2_HUD_HOST=::", "V2_HUD_PORT=13201"),
        @("V2_HUD_HOST=localhost", "V2_HUD_PORT=13201")
    )) {
        $target = Resolve-SmokeV2Url -Config (New-V2Config -V2EnvDev $lines) -StreamKey "aibyss:events-dev"
        Assert-Equal "http://127.0.0.1:13201" $target.Url ($lines -join " ")
        Assert-Equal $null $target.Problem
    }
}

Invoke-TestCase "v2-url-uses-a-specific-address-as-it-is" {
    $target = Resolve-SmokeV2Url -Config (New-V2Config -V2EnvDev @("V2_HUD_HOST=192.0.2.5", "V2_HUD_PORT=13201")) -StreamKey "aibyss:events-dev"
    Assert-Equal "http://192.0.2.5:13201" $target.Url
    Assert-Equal $null $target.Problem
}

Invoke-TestCase "v2-url-follows-the-mode-of-the-stream" {
    # 本番のストリームなら prod の設定（.env だけ）、それ以外は dev の設定（.env.dev が勝つ）。
    $config = New-V2Config -V2Env @("V2_HUD_HOST=192.0.2.5", "V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=13201")
    Assert-Equal "http://127.0.0.1:13201" (Resolve-SmokeV2Url -Config $config -StreamKey "aibyss:events-dev").Url
    Assert-Equal "http://192.0.2.5:13200" (Resolve-SmokeV2Url -Config $config -StreamKey "aibyss:events").Url
}

Invoke-TestCase "v2-url-reports-settings-it-cannot-use" {
    # 既定へ読み替えると、動いている V2 を不在と読み、字幕の判定が黙って外れる。
    $badPort = Resolve-SmokeV2Url -Config (New-V2Config -V2EnvDev @("V2_HUD_PORT=not-a-port")) -StreamKey "aibyss:events-dev"
    Assert-Equal $null $badPort.Url
    Assert-Match $badPort.Problem 'ポート番号として読めません'

    $ipv6 = Resolve-SmokeV2Url -Config (New-V2Config -V2EnvDev @("V2_HUD_HOST=::1", "V2_HUD_PORT=13201")) -StreamKey "aibyss:events-dev"
    Assert-Equal $null $ipv6.Url
    Assert-Match $ipv6.Problem 'IPv4'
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
    # シェルから継承した tracing のどの綴りが立っていても、スモークの発話を LangSmith へ送らない。
    $tracingNames = @("LANGSMITH_TRACING", "LANGSMITH_TRACING_V2", "LANGCHAIN_TRACING", "LANGCHAIN_TRACING_V2")
    foreach ($name in $tracingNames) {
        $fixture.Environment[$name] = "true"
    }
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
    Assert-True ($null -ne $environment.L2_C2_URL_READONLY -and $environment.L2_C2_URL_READONLY -eq "") "読み取り専用の C2 も空文字で渡す（戻ると dev のスモークが本番の C2 を読む）"
    foreach ($name in $tracingNames) {
        Assert-Equal "false" $environment.$name $name
    }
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

Invoke-TestCase "real-prod-stream-is-refused-without-allow-prod" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $run = Invoke-RealSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events")
    Assert-Equal 2 $run.ExitCode $run.Text
    Assert-Match $run.Text 'AllowProd'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "何も流さない"
}

Invoke-TestCase "real-allow-prod-reaches-the-prod-stream" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -StreamKey "aibyss:events"
    $run = Invoke-RealSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events", "-AllowProd")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal "aibyss:events" @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")[0].env.REDIS_STREAM_KEY
}

Invoke-TestCase "real-c2-not-ok-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthStatus 503 -C2HealthBody '{"status":"degraded","stream":"aibyss:events-dev","reason":"consumer_stopped","last_read_age_sec":null}'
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

Invoke-TestCase "c2-disabled-reason-is-given-only-for-disabled" {
    $disabled = Get-SmokeC2DisabledReason -Health ([pscustomobject]@{ State = "disabled"; StatusCode = 200; Body = $null })
    Assert-Match $disabled 'C2 の /health が disabled です。REDIS_URL が空で、イベントを受け取っていません'
    foreach ($state in @("ok", "degraded", "unexpected", "unreachable")) {
        Assert-Equal $null (Get-SmokeC2DisabledReason -Health ([pscustomobject]@{ State = $state; StatusCode = $null; Body = $null })) $state
    }
}

Invoke-TestCase "real-c2-disabled-says-why-and-does-not-suggest-a-start" {
    # disabled は HTTP 200 なので「200 ではありません」は矛盾する。動いているので、起動の案内に従っても直らない。
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthBody '{"status":"disabled","stream":"aibyss:events-dev"}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2 の /health が disabled です。REDIS_URL が空で、イベントを受け取っていません'
    Assert-NotMatch $run.Text '200 ではありません'
    Assert-NotMatch $run.Text 'aibyss\.ps1 start'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-c2-stopped-still-suggests-a-start" {
    # 起動の案内は、起動すれば直るときのためのもの。
    $fixture = New-SmokeFixture -Events (Get-GoodEvents)
    $fixture.C2Url = "http://127.0.0.1:$(New-ReservedTcpPort)"
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'C2 の /health が 200 ではありません'
    Assert-Match $run.Text 'aibyss\.ps1 start'
}

Invoke-TestCase "smokes-stop-on-a-disabled-c2-before-the-start-hint" {
    # grounded は止めているので流せない。戻したときに抜けていないことを読んで確かめる。
    foreach ($path in @($script:RealSmoke, $script:GroundedSmoke)) {
        Assert-Equal 1 @(Get-ScriptCommandName -Path $path | Where-Object { $_ -eq "Get-SmokeC2DisabledReason" }).Count (Split-Path -Leaf $path)
        $text = [System.IO.File]::ReadAllText($path)
        Assert-True ($text.IndexOf("Get-SmokeC2DisabledReason") -lt $text.IndexOf("C2 の /health が 200 ではありません")) "$(Split-Path -Leaf $path): 起動の案内より先に確かめる"
    }
}

Invoke-TestCase "real-v2-degraded-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthStatus 503 -V2HealthBody '{"status":"degraded","stream":"aibyss:events-dev","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

# 別のストリームを読むサービスへ流すと、待ったあとで「イベントが揃わない」と違う理由で赤くなる。

Invoke-TestCase "real-c2-on-another-stream-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthBody '{"status":"ok","stream":"aibyss:events","last_read_age_sec":0.5}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2: port \d+ は aibyss:events を読んでいます \(期待: aibyss:events-dev\)'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-c2-without-a-stream-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -C2HealthBody '{"status":"ok","last_read_age_sec":0.5}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2: .*古いプロセス'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-v2-on-another-stream-fails-before-emitting" {
    # dev の smoke のときに、prod の V2 が同じポートで動いている。
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthBody '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: port \d+ は aibyss:events を読んでいます \(期待: aibyss:events-dev\)'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "real-v2-without-a-stream-fails-before-emitting" {
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthBody '{"status":"ok","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*古いプロセス'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "smokes-compare-the-stream-before-emitting" {
    # grounded は止めているので流せない。戻したときに照合が抜けていないことを読んで確かめる。
    foreach ($path in @($script:RealSmoke, $script:GroundedSmoke)) {
        Assert-Equal 2 @(Get-ScriptCommandName -Path $path | Where-Object { $_ -eq "Get-SmokeStreamProblem" }).Count "$(Split-Path -Leaf $path): C2 と V2 の 2 か所"
    }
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

Invoke-TestCase "real-v2-disabled-does-not-require-the-caption" {
    # REDIS_URL が空の V2 はバスを読まないので、hud.caption は作られない。
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events -V2HealthBody '{"status":"disabled","stream":"aibyss:events-dev","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $run = Invoke-RealSmoke -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'hud\.caption は判定しません'
}

Invoke-TestCase "real-reads-the-timeline-again-until-it-is-complete" {
    # C2 はバスから非同期に読むので、エミッタが終わった直後の応答は欠けていることがある。
    $partial = ConvertTo-TimelineBody -Events @((New-Event "utterance.final" 0))
    $timeline = @{ Status = 200; Bodies = @($partial, $partial, (ConvertTo-TimelineBody -Events (Get-GoodEvents))) }
    $fixture = New-SmokeFixture
    $fixture.C2Url = (Start-FakeHttpServer -Routes @{
        "/health"   = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":0.5}' }
        "/timeline" = $timeline
    }).Url
    $run = Invoke-RealSmoke -Fixture $fixture -TimelineTimeoutSec 20
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 3 $timeline["Calls"] "揃うまで読み直し、揃ったら読むのをやめる"
}

# -V2Url を省略する経路は、写しの中の V2 の .env を読む（実の V2 へ接続しない）。

Invoke-TestCase "smokes-look-up-the-v2-address-when-it-is-omitted" {
    # 固定の 127.0.0.1:3200 へ戻すと、特定のアドレスで待ち受ける V2 を「動いていない」と読む。
    foreach ($path in @($script:RealSmoke, $script:GroundedSmoke)) {
        Assert-Equal "" (Get-ParamDefault -Path $path -Name "V2Url") (Split-Path -Leaf $path)
        Assert-True ("Resolve-SmokeV2Url" -in @(Get-ScriptCommandName -Path $path)) (Split-Path -Leaf $path)
    }
}

Invoke-TestCase "omitted-v2-url-finds-a-v2-on-a-specific-address" {
    # 127.0.0.1 からは見えない V2 が壊れている。不在と読み違えると、字幕の判定を外して PASS してしまう。
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events -V2HealthStatus 0
    $port = Get-FreeTcpPort
    [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $port -Routes @{
        "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events-dev","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}' }
    })
    $copy = New-SmokeScriptCopy -V2EnvDev @("V2_HUD_HOST=127.0.0.2", "V2_HUD_PORT=$port")
    $run = Invoke-SmokeCopy -Copy $copy -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'HTTP 503'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
}

Invoke-TestCase "omitted-v2-url-reads-all-interfaces-as-loopback" {
    # 見つかった V2 が動いているなら、hud.caption を判定する。
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events -V2HealthStatus 0
    $port = Get-FreeTcpPort
    [void](Start-FakeHttpServer -Port $port -Routes @{
        "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":0,"loopback":0,"lan":0}}' }
    })
    $copy = New-SmokeScriptCopy -V2EnvDev @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=$port")
    $run = Invoke-SmokeCopy -Copy $copy -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'hud\.caption が 0 件'
}

Invoke-TestCase "omitted-v2-url-absent-v2-stays-optional" {
    # V2_HUD_HOST が書いてあっても、応答がなければ不在の扱い（V2 を止めて流す dummy の E2E を赤くしない）。
    $events = @((New-Event "utterance.final" 0), (New-Event "llm.final" 1), (New-Event "tts.done" 2))
    $fixture = New-SmokeFixture -Events $events -V2HealthStatus 0
    $copy = New-SmokeScriptCopy -V2EnvDev @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=$(New-ReservedTcpPort)")
    $run = Invoke-SmokeCopy -Copy $copy -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'hud\.caption は判定しません'
}

Invoke-TestCase "omitted-v2-url-with-an-unusable-setting-fails-before-emitting" {
    foreach ($case in @(
        @{ Lines = @("V2_HUD_PORT=not-a-port"); Pattern = 'ポート番号として読めません' },
        @{ Lines = @("V2_HUD_HOST=::1", "V2_HUD_PORT=$(New-ReservedTcpPort)"); Pattern = 'IPv4' }
    )) {
        $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthStatus 0
        $copy = New-SmokeScriptCopy -V2EnvDev $case.Lines
        $run = Invoke-SmokeCopy -Copy $copy -Fixture $fixture
        Assert-Equal 1 $run.ExitCode $run.Text
        Assert-Match $run.Text $case.Pattern
        Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
    }
}

Invoke-TestCase "omitted-v2-url-uses-the-settings-of-the-prod-stream" {
    # .env の接続先の V2 だけが壊れている。本番へ流すときはそちらを見て止まる。
    $fixture = New-SmokeFixture -Events (Get-GoodEvents) -V2HealthStatus 0 -StreamKey "aibyss:events"
    $prodPort = Get-FreeTcpPort
    [void](Start-FakeHttpServer -Port $prodPort -Routes @{
        "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}' }
    })
    $copy = New-SmokeScriptCopy -V2Env @("V2_HUD_PORT=$prodPort") -V2EnvDev @("V2_HUD_PORT=$(New-ReservedTcpPort)")
    $run = Invoke-SmokeCopy -Copy $copy -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events", "-AllowProd")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'HTTP 503'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "発話を流さない"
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

# 今の L2 では必ず FAIL するので、向き先の確認の直後で止めている。本体の判定のテストは、L2 が実際に出す payload を
# 固定する回帰テストと一緒に戻す（偽の応答だけで緑にすると、L2 が出せない判定の壊れを検知できない）。

function New-GroundedFixture {
    <#
    .SYNOPSIS
        Grounded の smoke の前提が全部揃った偽の環境を用意する。

    .DESCRIPTION
        鍵も index もあり C2 も V2 も正常なので、止める処理がなければエミッタ（real LLM）まで進む。

    .OUTPUTS
        New-SmokeFixture の結果
    #>
    $fixture = New-SmokeFixture -EnvLines @("OPENAI_API_KEY=dummy-for-test")
    $index = Join-Path (Join-Path $fixture.L2Dir "data") "index"
    New-Item -ItemType Directory -Force -Path $index | Out-Null
    foreach ($name in @("chunks.json", "embeddings.npy")) {
        Set-Content -LiteralPath (Join-Path $index $name) -Value "x" -Encoding UTF8
    }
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

Invoke-TestCase "grounded-stops-before-the-paid-emitter" {
    $fixture = New-GroundedFixture
    $run = Invoke-GroundedSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] このスモークは今は使えません'
    Assert-Match $run.Text 'retrieval\.json' "理由を出す"
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "real LLM を呼ばない"
}

Invoke-TestCase "grounded-stops-right-after-the-target-check" {
    # L2 の場所も C2 も見ないうちに止める。前提が崩れていても、理由は同じ。
    $fixture = New-GroundedFixture
    $fixture.L2Dir = Join-Path $fixture.Dir "no-such-l2"
    $fixture.C2Url = "http://127.0.0.1:$(New-ReservedTcpPort)"
    $run = Invoke-GroundedSmoke -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'このスモークは今は使えません'
    Assert-NotMatch $run.Text 'aibyss-lab-lounge が見つかりません'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count
}

Invoke-TestCase "grounded-prod-is-refused-without-allow-prod" {
    $fixture = New-GroundedFixture
    $run = Invoke-GroundedSmoke -Fixture $fixture -Arguments @("-StreamKey", "aibyss:events")
    Assert-Equal 2 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "何も流さない"
}

Invoke-TestCase "grounded-stop-leaves-the-shell-unchanged" {
    $fixture = New-GroundedFixture
    $after = Invoke-SameShellRun -Fixture $fixture -ScriptPath $script:GroundedSmoke
    Assert-Equal 1 $after.code
    Assert-ShellUnchanged -After $after
    Assert-Equal $null $after.L2_ENABLE_RAG
    Assert-Equal $null $after.L2_DEBUG_ARTIFACTS
    Assert-Equal (Resolve-Path -LiteralPath $fixture.Dir).Path $after.cwd
}

Complete-TestFile -ResultPath $ResultPath
