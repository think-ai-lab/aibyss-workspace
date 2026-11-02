# start-services.ps1 を丸ごと別のプロセスで流すテスト。
# 窓を開かないよう、起動が必要になる組み合わせは -DryRun か、Start-Process を隠した写しで流す。実サービスへは接続しない
# （ポートは overrides で差し替え、LAN 側のアドレスは 127.0.0.2、docker と netsh は偽物）。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")

$script:StartScript = Join-Path $script:ScriptsDir "start-services.ps1"
$script:PinnedImage = "voicevox/voicevox_engine:cpu-0.26.0"

function New-StartFixture {
    <#
    .SYNOPSIS
        偽のリポジトリの配置とポートの差し替えを作る。

    .PARAMETER V2EnvLines
        V2 の .env に足す行。

    .PARAMETER V2EnvDevLines
        V2 の .env.dev に足す行。

    .PARAMETER OmitC2DevEnv
        C2 の .env.dev を置かない。

    .PARAMETER OmitV2Env
        V2 の .env を置かない。

    .PARAMETER OmitV2DevEnv
        V2 の .env.dev を置かない。

    .PARAMETER LanAddresses
        LAN 側のアドレスとして試すもの。

    .PARAMETER PortsInEnvFiles
        C2 と V2 のポートを overrides の ports ではなく .env に書く（C2 は .env が prod、.env.dev が dev）。
        どれも OS に選ばせた高位ポート。既定のポートも default_ports で高位へ差し替えるので、
        .env を読む処理が壊れても実ポートへは行かない。

    .OUTPUTS
        PSCustomObject（Dir, RepoRoot, Ports, OverridesPath）
    #>
    param(
        [string[]]$V2EnvLines = @(),
        [string[]]$V2EnvDevLines = @(),
        [switch]$OmitC2DevEnv,
        [switch]$OmitV2Env,
        [switch]$OmitV2DevEnv,
        [string[]]$LanAddresses = @("127.0.0.2"),
        [switch]$PortsInEnvFiles
    )

    $sandbox = New-TestSandbox
    $repoRoot = Join-Path $sandbox "repos"
    foreach ($repo in @("aibyss-coral-chronicle", "aibyss-nautilus-v2", "aibyss-lab-lounge")) {
        $scripts = Join-Path (Join-Path $repoRoot $repo) "scripts"
        New-Item -ItemType Directory -Force -Path $scripts | Out-Null
        # 中身は使わない（窓を開く手順まで進むのは記録だけのテストで、他のテストでは進んだこと自体が失敗になる）。
        foreach ($name in @("run_dev.ps1", "run_prod.ps1", "run_irodori_sidecar.ps1")) {
            Set-Content -LiteralPath (Join-Path $scripts $name) -Value "exit 99" -Encoding UTF8
        }
        # 実物と同じく、.env は本番、.env.dev は dev のストリームを読む。
        Set-Content -LiteralPath (Join-Path (Join-Path $repoRoot $repo) ".env") -Value "REDIS_STREAM_KEY=aibyss:events" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path (Join-Path $repoRoot $repo) ".env.dev") -Value "REDIS_STREAM_KEY=aibyss:events-dev" -Encoding UTF8
    }
    if ($OmitC2DevEnv) {
        Remove-Item -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-coral-chronicle") ".env.dev")
    }
    if ($V2EnvLines.Count -gt 0) {
        Add-Content -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-nautilus-v2") ".env") -Value $V2EnvLines -Encoding UTF8
    }
    if ($V2EnvDevLines.Count -gt 0) {
        Add-Content -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-nautilus-v2") ".env.dev") -Value $V2EnvDevLines -Encoding UTF8
    }
    if ($OmitV2Env) {
        Remove-Item -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-nautilus-v2") ".env")
    }
    if ($OmitV2DevEnv) {
        Remove-Item -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-nautilus-v2") ".env.dev")
    }

    $ports = @{
        Redis    = Get-FreeTcpPort
        Voicevox = Get-FreeTcpPort
        C2Dev    = Get-FreeTcpPort
        C2Prod   = Get-FreeTcpPort
        V2       = Get-FreeTcpPort
        Irodori  = Get-FreeTcpPort
    }
    $overridePorts = $ports.Clone()
    $defaultPorts = @{}
    if ($PortsInEnvFiles) {
        $defaultPorts = @{ C2Prod = Get-FreeTcpPort; C2Dev = Get-FreeTcpPort; V2 = Get-FreeTcpPort }
        $c2Dir = Join-Path $repoRoot "aibyss-coral-chronicle"
        Add-Content -LiteralPath (Join-Path $c2Dir ".env") -Value "C2_API_PORT=$($ports.C2Prod)" -Encoding UTF8
        if (-not $OmitC2DevEnv) {
            Add-Content -LiteralPath (Join-Path $c2Dir ".env.dev") -Value "C2_API_PORT=$($ports.C2Dev)" -Encoding UTF8
        }
        Add-Content -LiteralPath (Join-Path (Join-Path $repoRoot "aibyss-nautilus-v2") ".env") -Value "V2_HUD_PORT=$($ports.V2)" -Encoding UTF8
        foreach ($name in @("C2Prod", "C2Dev", "V2")) {
            $overridePorts.Remove($name)
        }
    }
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{
        repo_root          = $repoRoot
        ports              = $overridePorts
        default_ports      = $defaultPorts
        wait_sec           = @{ Voicevox = 1; Irodori = 1; C2 = 1; V2 = 1 }
        lan_addresses      = @($LanAddresses)
        connect_timeout_ms = 500
        lan_timeout_ms     = 400
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8

    return [pscustomobject]@{ Dir = $sandbox; RepoRoot = $repoRoot; Ports = $ports; OverridesPath = $overridesPath }
}

function Get-HealthyDockerRule {
    <#
    .SYNOPSIS
        全部が正常なときの docker の振る舞いを返す。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER Override
        先頭に足す振る舞い（先に一致したものが使われる）。

    .OUTPUTS
        hashtable の配列
    #>
    param($Fixture, [hashtable[]]$Override = @())

    $psText = "aibyss-workspace-redis-1`t127.0.0.1:$($Fixture.Ports.Redis)->6379/tcp`naibyss-voicevox`t127.0.0.1:$($Fixture.Ports.Voicevox)->50021/tcp`n"
    # WHY: --format の全文で比べる。偽物は書式を見ずに決まった出力を返すので、前方一致だと、区切りのタブやイメージの項目を
    #      壊しても緑のまま。実物では列を読めず、0.0.0.0 の公開の見落としやイメージの読み違いになる。
    #      --filter の値は cmd が ^ を消すので、\S+ で受ける。
    return @($Override) + @(
        @{ match = "^info"; stdout = "29.0.0" },
        @{ match = "^compose up"; exit = 0 },
        @{ match = '^ps -a --filter \S+ --format \{\{\.Image\}\}$'; stdout = "$script:PinnedImage`n" },
        @{ match = '^ps --format \{\{\.Names\}\}\\t\{\{\.Ports\}\}$'; stdout = $psText }
    )
}

function Start-HealthyServices {
    <#
    .SYNOPSIS
        全部が正常な状態を偽のサーバで作る。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER C2Port
        C2 のポート（既定は dev）。

    .PARAMETER Stream
        C2 と V2 が読んでいるストリーム（既定は dev）。

    .PARAMETER SkipC2
        C2 を立てない。

    .PARAMETER SkipV2
        V2 を立てない。

    .PARAMETER SkipVoicevox
        VOICEVOX を立てない。

    .PARAMETER SkipRedis
        Redis を立てない。
    #>
    param($Fixture, [int]$C2Port = 0, [string]$Stream = "aibyss:events-dev", [switch]$SkipC2, [switch]$SkipV2, [switch]$SkipVoicevox, [switch]$SkipRedis)

    if (-not $SkipRedis) {
        [void](Start-FakeTcpListener -Port $Fixture.Ports.Redis)
    }
    if (-not $SkipVoicevox) {
        [void](Start-FakeHttpServer -Port $Fixture.Ports.Voicevox -Routes @{ "/version" = @{ Status = 200; Body = '"0.26.0"' } })
    }
    if (-not $SkipC2) {
        $port = if ($C2Port) { $C2Port } else { $Fixture.Ports.C2Dev }
        [void](Start-FakeHttpServer -Port $port -Routes @{ "/health" = @{ Status = 200; Body = "{`"status`":`"ok`",`"stream`":`"$Stream`",`"last_read_age_sec`":1.0}" } })
    }
    if (-not $SkipV2) {
        [void](Start-FakeHttpServer -Port $Fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = "{`"status`":`"ok`",`"stream`":`"$Stream`",`"ws_clients`":{`"total`":0,`"loopback`":0,`"lan`":0}}" } })
    }
}

function Invoke-StartServices {
    <#
    .SYNOPSIS
        偽のコマンドを優先して start-services.ps1 を流す。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER DockerRules
        docker の振る舞い。

    .PARAMETER NetshText
        netsh の出力。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Scenario）
    #>
    param($Fixture, [hashtable[]]$DockerRules, [string]$NetshText = "", [string[]]$Arguments = @())

    $scenario = New-FakeToolScenario -Directory $Fixture.Dir -Rules @{
        docker = $DockerRules
        netsh  = @(@{ match = "excludedportrange"; stdout = $NetshText })
    }
    $environment = Get-FakeToolEnvironment -Scenario $scenario
    $result = Invoke-ChildScript -ScriptPath $script:StartScript -Environment $environment `
        -Arguments (@("-OverridesPath", $Fixture.OverridesPath) + $Arguments)
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)"; Scenario = $scenario }
}

function Assert-NoDockerChange {
    <#
    .SYNOPSIS
        docker の状態を変える呼び出しがなかったことを確かめる。

    .PARAMETER Run
        Invoke-StartServices の結果。
    #>
    param($Run)
    $changing = @(Read-FakeToolCalls -Scenario $Run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^(compose up|run|start|stop|rm|restart|kill|pull)' })
    Assert-Equal 0 $changing.Count "docker の状態を変えた: $(@($changing | ForEach-Object { $_.joined }) -join ' / ')"
}

Invoke-TestCase "dry-run-all-healthy-exits-0" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[dry-run\] docker compose up -d --wait --wait-timeout 60 redis'
    Assert-Match $run.Text '問題なし'
    Assert-NotMatch $run.Text '\[FAIL\]'
    Assert-NotMatch $run.Text '起動完了' "dry-run は何も起動していない"
    Assert-NoDockerChange -Run $run
}

Invoke-TestCase "dry-run-nothing-running-says-what-it-would-do" {
    $fixture = New-StartFixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture -Override @(@{ match = "^ps -a"; stdout = "" })) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[dry-run\] docker run -d --name aibyss-voicevox'
    Assert-Match $run.Text '\[dry-run\] C2 の窓を開き'
    Assert-Match $run.Text '\[dry-run\] V2 の窓を開き'
    Assert-NoDockerChange -Run $run
}

Invoke-TestCase "dry-run-names-the-script-of-the-mode" {
    # モードと起動スクリプトの対応を取り違えると、本番なのに dev のストリームを読む窓を開いてしまう。
    foreach ($mode in @("dev", "prod")) {
        $fixture = New-StartFixture
        Start-HealthyServices -Fixture $fixture -SkipC2 -SkipV2
        $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", $mode, "-DryRun", "-Irodori")
        Assert-Equal 0 $run.ExitCode $run.Text
        Assert-Match $run.Text "\[dry-run\] C2 の窓を開き、aibyss-coral-chronicle\\scripts\\run_$mode\.ps1 を流して"
        Assert-Match $run.Text "\[dry-run\] V2 の窓を開き、aibyss-nautilus-v2\\scripts\\run_$mode\.ps1 を流して"
        Assert-Match $run.Text '\[dry-run\] irodori-TTS の窓を開き、aibyss-lab-lounge\\scripts\\run_irodori_sidecar\.ps1 を流して'
        Assert-NotMatch $run.Text ([regex]::Escape($fixture.RepoRoot)) "手元のパスを出さない"
    }
}

Invoke-TestCase "dry-run-irodori-is-opt-in" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $without = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-NotMatch $without.Text '\[dry-run\] irodori-TTS の窓'
    $with = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun", "-Irodori")
    Assert-Equal 0 $with.ExitCode $with.Text
    Assert-Match $with.Text '\[dry-run\] irodori-TTS の窓'
}

Invoke-TestCase "dry-run-redis-port-in-excluded-range-is-listed" {
    # 本番の start は compose up で赤くなる。-DryRun も VOICEVOX や C2 と同じく、問題なしと言わない。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipRedis
    $port = $fixture.Ports.Redis
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -NetshText "      $port       $port`n" -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] Redis: 起動しても bind できません'
    Assert-Match $run.Text "excludedportrange: $port\s+$port"
    Assert-Match $run.Text '判定: 問題があります'
    Assert-NoDockerChange -Run $run
}

Invoke-TestCase "dry-run-redis-running-does-not-read-the-excluded-range" {
    # 動いているなら bind できている。除外レンジを見るのは閉じているときだけ。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $port = $fixture.Ports.Redis
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -NetshText "      $port       $port`n" -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text '\[FAIL\] Redis'
}

Invoke-TestCase "docker-down-exits-1-and-lists-docker-and-redis" {
    $fixture = New-StartFixture
    $rules = @(@{ match = "^info"; exit = 1; stderr = "Cannot connect to the Docker daemon" })
    foreach ($arguments in @(@("-DryRun"), @())) {
        $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules -Arguments $arguments
        Assert-Equal 1 $run.ExitCode $run.Text
        Assert-Match $run.Text '\[FAIL\] Docker'
        Assert-Match $run.Text '\[FAIL\] Redis'
        Assert-NotMatch $run.Text '起動完了'
        Assert-NotMatch $run.Text '\[1/4\]' "Docker が使えないなら先へ進まない"
    }
    Assert-Match $run.Text '起動できていません'
}

Invoke-TestCase "dry-run-failure-does-not-claim-a-start-was-attempted" {
    $fixture = New-StartFixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules @(@{ match = "^info"; exit = 1 }) -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '判定: 問題があります'
    Assert-NotMatch $run.Text '起動できていません'
}

Invoke-TestCase "compose-failure-exits-1-before-any-window" {
    $fixture = New-StartFixture
    $rules = Get-HealthyDockerRule -Fixture $fixture -Override @(@{ match = "^compose up"; exit = 1; stderr = "container unhealthy" })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] Redis'
    Assert-NotMatch $run.Text '起動完了'
    Assert-NotMatch $run.Text '\[2/4\]' "VOICEVOX へ進まない"
    Assert-NotMatch $run.Text '\[3/4\]' "C2 の窓へ進まない"
    Assert-NotMatch $run.Text '\[4/4\]' "V2 の窓へ進まない"

    $compose = @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose' })
    Assert-Equal 1 $compose.Count
    Assert-Equal "compose up -d --wait --wait-timeout 60 redis" $compose[0].joined
}

Invoke-TestCase "compose-failure-attaches-the-excluded-range" {
    $fixture = New-StartFixture
    $port = $fixture.Ports.Redis
    $rules = Get-HealthyDockerRule -Fixture $fixture -Override @(@{ match = "^compose up"; exit = 1 })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules -NetshText "      $($port - 1)       $($port + 1)`n"
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text "excludedportrange: $($port - 1)\s+$($port + 1)"
}

Invoke-TestCase "all-healthy-exits-0-without-opening-windows" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '起動完了'
    Assert-Match $run.Text 'l2-start-dev\.bat'
    Assert-Match $run.Text 'l2-start-prod\.bat'
    Assert-Match $run.Text '/health が 200 のためスキップ'
    Assert-NotMatch $run.Text '\[FAIL\]'
    # Redis は port が開いていても毎回 compose up を流す。
    $compose = @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose up' })
    Assert-Equal 1 $compose.Count
    # Stream Deck などから流すと作業ディレクトリは別の場所になる。compose ファイルのある場所で流す。
    Assert-Equal (Split-Path -Parent $script:ScriptsDir) $compose[0].cwd
}

Invoke-TestCase "compose-success-with-redis-port-closed-is-listed" {
    # compose の成功を信じず、接続でも確かめる。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipRedis
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] Redis: 127\.0\.0\.1:$($fixture.Ports.Redis) へ接続できません"
    Assert-NotMatch $run.Text '起動完了'
}

Invoke-TestCase "c2-503-is-listed-and-does-not-open-a-window" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipC2
    [void](Start-FakeHttpServer -Port $fixture.Ports.C2Dev -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events-dev","reason":"consumer_stopped","last_read_age_sec":null}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2:'
    Assert-Match $run.Text 'consumer_stopped'
    Assert-NotMatch $run.Text '起動完了'
    Assert-NotMatch $run.Text '\[FAIL\] V2' "V2 は正常なので積まない"
}

Invoke-TestCase "v2-503-and-c2-503-are-both-listed" {
    # 全失敗を集計する。最初の失敗で止まらない。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipC2 -SkipV2
    [void](Start-FakeHttpServer -Port $fixture.Ports.C2Dev -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events-dev","reason":"consumer_stale","last_read_age_sec":20.5}' } })
    [void](Start-FakeHttpServer -Port $fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events-dev","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '\[FAIL\] C2:'
    Assert-Match $run.Text '\[FAIL\] V2:'
    Assert-Match $run.Text '\(2 件\)'
}

Invoke-TestCase "listening-without-health-endpoint-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipC2
    [void](Start-FakeHttpServer -Port $fixture.Ports.C2Dev -Routes @{})
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '\[FAIL\] C2:'
    Assert-Match $run.Text 'HTTP 404'
}

Invoke-TestCase "missing-env-file-lists-c2-without-opening-a-window" {
    $fixture = New-StartFixture -OmitC2DevEnv
    Start-HealthyServices -Fixture $fixture -SkipC2
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2:'
    Assert-Match $run.Text '\.env\.dev'
}

Invoke-TestCase "prod-mode-looks-at-the-prod-c2" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[3/4\] C2 \(prod, port $($fixture.Ports.C2Prod)\)"
}

Invoke-TestCase "prod-with-a-dev-v2-is-listed-and-does-not-claim-a-start" {
    # dev で確かめた後、V2 を止めずに prod を起動したとき。ポートが同じなので /health の 200 だけでは見分けられない。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    [void](Start-FakeHttpServer -Port $fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] V2: port $($fixture.Ports.V2) は aibyss:events-dev を読んでいます \(期待: aibyss:events\)"
    Assert-Match $run.Text '別のモードで動いています'
    Assert-Match $run.Text 'aibyss stop で止めてから流し直してください'
    Assert-NotMatch $run.Text '起動完了'
    Assert-NotMatch $run.Text "スキップ \(port $($fixture.Ports.V2)\)" "V2 をスキップしない"
    Assert-NotMatch $run.Text 'V2 起動確認' "窓を開かない"
}

Invoke-TestCase "dev-with-a-prod-v2-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipV2
    [void](Start-FakeHttpServer -Port $fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*aibyss:events を読んでいます \(期待: aibyss:events-dev\)'
    Assert-NotMatch $run.Text '起動完了'
}

Invoke-TestCase "dev-with-a-dev-v2-is-skipped" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
    Assert-Match $run.Text '起動完了 \(dev モード\)'
}

Invoke-TestCase "prod-with-a-prod-v2-is-skipped" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '起動完了 \(prod モード\)'
}

Invoke-TestCase "v2-without-a-stream-is-an-old-process" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipV2
    [void](Start-FakeHttpServer -Port $fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*古いプロセス'
    Assert-NotMatch $run.Text '起動完了'
}

Invoke-TestCase "c2-is-compared-too" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipC2
    [void](Start-FakeHttpServer -Port $fixture.Ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","last_read_age_sec":1.0}' } })
    $other = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $other.ExitCode $other.Text
    Assert-Match $other.Text '\[FAIL\] C2: .*aibyss:events を読んでいます \(期待: aibyss:events-dev\)'

    $old = New-StartFixture
    Start-HealthyServices -Fixture $old -SkipC2
    [void](Start-FakeHttpServer -Port $old.Ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","last_read_age_sec":1.0}' } })
    $oldRun = Invoke-StartServices -Fixture $old -DockerRules (Get-HealthyDockerRule -Fixture $old)
    Assert-Equal 1 $oldRun.ExitCode $oldRun.Text
    Assert-Match $oldRun.Text '\[FAIL\] C2: .*古いプロセス'
}

Invoke-TestCase "irodori-is-not-compared" {
    # irodori はイベントを読まないので、/health に stream がない。
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    [void](Start-FakeHttpServer -Port $fixture.Ports.Irodori -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Irodori")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text '\[FAIL\]'
}

Invoke-TestCase "ports-from-the-env-files-are-used-by-start-and-status" {
    # ポートが Windows の除外レンジに入ったときなど、README のとおりに .env で変えられること。
    $fixture = New-StartFixture -PortsInEnvFiles
    Start-HealthyServices -Fixture $fixture
    # -DryRun で流す（読み取りが壊れて別のポートを見ると、窓を開く手順まで進むため）。
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[3/4\] C2 \(dev, port $($fixture.Ports.C2Dev)\)"
    Assert-Match $run.Text "\[4/4\] V2 \(dev, port $($fixture.Ports.V2)\)"
    Assert-Match $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
    Assert-Match $run.Text '判定: 問題なし'

    $scenario = New-FakeToolScenario -Directory $fixture.Dir -Rules @{ docker = @(@{ match = "."; exit = 1 }) }
    $status = Invoke-ChildScript -ScriptPath (Join-Path $script:ScriptsDir "status.ps1") -Environment (Get-FakeToolEnvironment -Scenario $scenario) -Arguments @("-OverridesPath", $fixture.OverridesPath)
    $text = "$($status.StdOut)`n$($status.StdErr)"
    Assert-Match $text "C2 \(dev\)\s+port $($fixture.Ports.C2Dev)\s*: 正常"
    Assert-Match $text "V2 HUD\s+port $($fixture.Ports.V2)\s*: 正常"
}

Invoke-TestCase "prod-reads-the-ports-of-prod" {
    $fixture = New-StartFixture -PortsInEnvFiles
    # dev だけ V2 のポートを変える。prod は .env.dev を読まない。
    $devPort = Get-FreeTcpPort
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-nautilus-v2") ".env.dev") -Value "V2_HUD_PORT=$devPort" -Encoding UTF8
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $prod = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $prod.ExitCode $prod.Text
    Assert-Match $prod.Text "\[3/4\] C2 \(prod, port $($fixture.Ports.C2Prod)\)"
    Assert-Match $prod.Text "\[4/4\] V2 \(prod, port $($fixture.Ports.V2)\)"

    $dev = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Match $dev.Text "\[4/4\] V2 \(dev, port $devPort\)"
}

Invoke-TestCase "unreadable-port-is-listed-before-anything-starts" {
    $fixture = New-StartFixture -PortsInEnvFiles
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-nautilus-v2") ".env") -Value "V2_HUD_PORT=not-a-port" -Encoding UTF8
    # -DryRun で流す（読み取りが壊れると、窓を開く手順まで進むため）。
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: V2_HUD_PORT の値 ''not-a-port'' をポート番号として読めません'
    Assert-NotMatch $run.Text '起動完了'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "docker へ進まない"
}

Invoke-TestCase "prod-keeps-going-with-an-unreadable-v2-port-of-dev" {
    # prod は .env.dev を読まない。dev の書き損じで、配信の直前に本番の起動を止めない。
    $fixture = New-StartFixture -PortsInEnvFiles
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-nautilus-v2") ".env.dev") -Value "V2_HUD_PORT=oops" -Encoding UTF8
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    # -DryRun で流す（読み取りが壊れると、窓を開く手順まで進むため）。
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'V2: V2_HUD_PORT の値 ''oops'' をポート番号として読めません \(dev の設定.*このモードでは使わないので続けます'
    Assert-NotMatch $run.Text '\[FAIL\]'
    Assert-Match $run.Text '判定: 問題なし'
    # V2 の確認は、そのモードのポートだけを見るので省かない。
    Assert-NotMatch $run.Text '確認を省きました'
    Assert-Match $run.Text "loopback のみを確認 \(port .*$($fixture.Ports.V2)"
}

Invoke-TestCase "prod-keeps-going-with-an-unreadable-c2-port-of-dev" {
    $fixture = New-StartFixture -PortsInEnvFiles
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-coral-chronicle") ".env.dev") -Value "C2_API_PORT=oops" -Encoding UTF8
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'C2: C2_API_PORT の値 ''oops'' をポート番号として読めません \(dev の設定.*このモードでは使わないので続けます'
    # どのポートを確かめればよいか分からない。確かめていないことを言わないと、緑を信じてしまう。
    Assert-Match $run.Text 'C2 \(dev\): ポートを読めないので、LAN へ出ていないかの確認を省きました'
    Assert-NotMatch $run.Text '\[FAIL\]'
    Assert-Match $run.Text '判定: 問題なし'
    Assert-Match $run.Text "loopback のみを確認 \(port .*$($fixture.Ports.C2Prod)"
}

Invoke-TestCase "dev-keeps-going-with-an-unreadable-c2-port-of-prod" {
    # .env の値は dev で上書きされるので、dev の C2 は読める。読めないのは prod の分だけ。
    $fixture = New-StartFixture -PortsInEnvFiles
    $c2Dir = Join-Path $fixture.RepoRoot "aibyss-coral-chronicle"
    Add-Content -LiteralPath (Join-Path $c2Dir ".env") -Value "C2_API_PORT=oops" -Encoding UTF8
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'C2: C2_API_PORT の値 ''oops'' をポート番号として読めません \(prod の設定.*このモードでは使わないので続けます'
    Assert-Match $run.Text 'C2 \(prod\): ポートを読めないので、LAN へ出ていないかの確認を省きました'
    Assert-NotMatch $run.Text '\[FAIL\]'
}

Invoke-TestCase "unreadable-port-of-the-mode-still-stops-c2-in-prod" {
    $fixture = New-StartFixture -PortsInEnvFiles
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-coral-chronicle") ".env") -Value "C2_API_PORT=oops" -Encoding UTF8
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2: C2_API_PORT の値 ''oops'' をポート番号として読めません \(prod の設定'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "docker へ進まない"
}

Invoke-TestCase "unreadable-port-of-the-mode-still-stops-v2-in-prod" {
    # 使わないモードの扱いへ入れると、ポートのないまま V2 の手順まで進み、窓を開いて上限まで待ってから分かりにくい赤になる。
    $fixture = New-StartFixture -PortsInEnvFiles
    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-nautilus-v2") ".env") -Value "V2_HUD_PORT=oops" -Encoding UTF8
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: V2_HUD_PORT の値 ''oops'' をポート番号として読めません \(prod の設定'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "docker へ進まない"
}

Invoke-TestCase "voicevox-version-mismatch-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipVoicevox
    [void](Start-FakeHttpServer -Port $fixture.Ports.Voicevox -Routes @{ "/version" = @{ Status = 200; Body = '"0.20.0"' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '\[FAIL\] VOICEVOX'
    Assert-Match $run.Text '0\.20\.0'
}

Invoke-TestCase "voicevox-start-failure-attaches-the-excluded-range" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipVoicevox
    $port = $fixture.Ports.Voicevox
    $rules = Get-HealthyDockerRule -Fixture $fixture -Override @(
        @{ match = "^ps -a"; stdout = "" },
        @{ match = "^run"; exit = 125; stderr = "bind: An attempt was made to access a socket" }
    )
    $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules -NetshText "      $port       $port     *`n"
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX'
    Assert-Match $run.Text "excludedportrange: $port\s+$port"
    Assert-NotMatch $run.Text '起動完了'
}

Invoke-TestCase "no-voicevox-skips-it-but-still-guards-the-port" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture -SkipVoicevox
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun", "-NoVoicevox")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^ps -a' }).Count

    [void](Start-FakeTcpListener -Port $fixture.Ports.Voicevox -Address "127.0.0.2")
    $exposed = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun", "-NoVoicevox")
    Assert-Equal 1 $exposed.ExitCode $exposed.Text
    Assert-Match $exposed.Text '\[FAIL\] VOICEVOX'
}

Invoke-TestCase "redis-reachable-from-lan-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    [void](Start-FakeTcpListener -Port $fixture.Ports.Redis -Address "127.0.0.2")
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '\[FAIL\] Redis'
    Assert-Match $run.Text '127\.0\.0\.2'
    Assert-NotMatch $run.Text '起動完了'
}

Invoke-TestCase "both-c2-ports-are-guarded" {
    # どちらのモードで流しても、dev と prod の両方の port を確かめる。
    foreach ($mode in @("dev", "prod")) {
        $fixture = New-StartFixture
        if ($mode -eq "dev") {
            Start-HealthyServices -Fixture $fixture
        } else {
            Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
        }
        # HTTP.sys は同じポートを生の TCP と共有できないので、LAN 側の口も偽の HTTP サーバで作る。
        [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $fixture.Ports.C2Dev -Routes @{})
        [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $fixture.Ports.C2Prod -Routes @{})
        $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", $mode, "-DryRun")
        Assert-Equal 1 $run.ExitCode "$mode $($run.Text)"
        Assert-Match $run.Text '\[FAIL\] C2 \(dev\)' $mode
        Assert-Match $run.Text '\[FAIL\] C2 \(prod\)' $mode
    }
}

Invoke-TestCase "docker-publish-on-all-interfaces-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $rules = Get-HealthyDockerRule -Fixture $fixture -Override @(@{ match = "^ps --format"; stdout = "aibyss-workspace-redis-1`t0.0.0.0:$($fixture.Ports.Redis)->6379/tcp`n" })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode
    Assert-Match $run.Text '\[FAIL\] Redis'
    Assert-Match $run.Text '0\.0\.0\.0'
}

Invoke-TestCase "voicevox-publish-on-all-interfaces-is-listed" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $rules = Get-HealthyDockerRule -Fixture $fixture -Override @(@{ match = "^ps --format"; stdout = "aibyss-voicevox`t0.0.0.0:$($fixture.Ports.Voicevox)->50021/tcp`n" })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules $rules -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX: コンテナ aibyss-voicevox'
    Assert-Match $run.Text '0\.0\.0\.0'
}

Invoke-TestCase "each-mode-reads-its-own-v2-host" {
    # .env と .env.dev で値が違うとき、prod は .env だけを読む。
    $prod = New-StartFixture -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -V2EnvDevLines @("V2_HUD_HOST=127.0.0.1")
    Start-HealthyServices -Fixture $prod -C2Port $prod.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $prod.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":1,"loopback":0,"lan":1}}' } })
    $prodRun = Invoke-StartServices -Fixture $prod -DockerRules (Get-HealthyDockerRule -Fixture $prod) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $prodRun.ExitCode $prodRun.Text
    Assert-NotMatch $prodRun.Text '\[dry-run\] V2 の窓' "127.0.0.2 の V2 を見つける"

    $dev = New-StartFixture -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -V2EnvDevLines @("V2_HUD_HOST=127.0.0.1")
    Start-HealthyServices -Fixture $dev
    $devRun = Invoke-StartServices -Fixture $dev -DockerRules (Get-HealthyDockerRule -Fixture $dev) -Arguments @("-DryRun")
    Assert-Equal 0 $devRun.ExitCode $devRun.Text
    Assert-NotMatch $devRun.Text '\[dry-run\] V2 の窓' "127.0.0.1 の V2 を見つける"
}

Invoke-TestCase "prod-without-the-v2-env-file-is-listed" {
    $fixture = New-StartFixture -OmitV2Env
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: 起動に要るファイルがありません: .*\.env'
    Assert-NotMatch $run.Text '\[dry-run\] V2 の窓'
}

Invoke-TestCase "v2-on-lan-fails-unless-the-host-says-lan" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    # HTTP.sys は同じポートを生の TCP と共有できないので、LAN 側の口も偽の HTTP サーバで作る。
    [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $fixture.Ports.V2 -Routes @{})

    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2'

    Add-Content -LiteralPath (Join-Path (Join-Path $fixture.RepoRoot "aibyss-nautilus-v2") ".env") -Value "V2_HUD_HOST=0.0.0.0" -Encoding UTF8
    $allowed = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $allowed.ExitCode $allowed.Text
    Assert-Match $allowed.Text 'V2_HUD_HOST'
    Assert-NotMatch $allowed.Text '0\.0\.0\.0' "指定の値そのものは表示しない"
}

Invoke-TestCase "v2-reachable-from-lan-with-a-loopback-host-is-listed" {
    # OBS を同じ機械へ戻して .env を 127.0.0.1 にしたのに、0.0.0.0 で動いている古い V2 を止めていないとき。
    foreach ($hudHost in @("127.0.0.1", "localhost")) {
        $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=$hudHost")
        Start-HealthyServices -Fixture $fixture
        [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $fixture.Ports.V2 -Routes @{})
        $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
        Assert-Equal 1 $run.ExitCode "$hudHost $($run.Text)"
        Assert-Match $run.Text "\[FAIL\] V2: port $($fixture.Ports.V2) が LAN 側のアドレス"
    }
}

Invoke-TestCase "loopback-host-has-no-obs-note-and-stays-guarded" {
    $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=127.0.0.1")
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text 'LAN からの接続がまだありません' "LAN へ出していないなら OBS の案内を出さない"
    Assert-NotMatch $run.Text '確認から外します'
    Assert-Match $run.Text "loopback のみを確認 \(port .*$($fixture.Ports.V2)"
}

Invoke-TestCase "ipv6-host-is-listed-without-opening-a-window" {
    # 接続の確認は IPv4 だけなので、動いているかを確かめられない。
    foreach ($hudHost in @("::1", "fe80::1")) {
        $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=$hudHost")
        Start-HealthyServices -Fixture $fixture -SkipV2
        $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
        Assert-Equal 1 $run.ExitCode "$hudHost $($run.Text)"
        Assert-Match $run.Text '\[FAIL\] V2: .*IPv4 のアドレスを書いてください'
        Assert-NotMatch $run.Text '\[dry-run\] V2 の窓' "窓を開かない"
    }
}

Invoke-TestCase "all-interfaces-ipv6-host-is-allowed" {
    # :: は全 NIC の指定で、127.0.0.1 でも届く。
    $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=::")
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '確認から外します'
    # 動いている V2 を見つけること。閉じて見えると、窓をもう 1 つ開いて bind に失敗する。
    Assert-Match $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
}

Invoke-TestCase "no-lan-address-does-not-claim-loopback-only" {
    # LAN へ接続を試していないのに「loopback のみを確認」と緑で言わない。
    $fixture = New-StartFixture -LanAddresses @()
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'LAN の確認なし'
    Assert-NotMatch $run.Text 'loopback のみを確認'
}

Invoke-TestCase "lan-address-checked-says-loopback-only" {
    $fixture = New-StartFixture
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Match $run.Text 'loopback のみを確認'
    Assert-NotMatch $run.Text 'LAN の確認なし'
}

Invoke-TestCase "v2-lan-clients-zero-is-a-yellow-note-not-a-failure" {
    $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=0.0.0.0")
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'LAN からの接続がまだありません'
}

Invoke-TestCase "v2-on-a-specific-nic-is-probed-there" {
    $fixture = New-StartFixture -V2EnvLines @("V2_HUD_HOST=127.0.0.2")
    Start-HealthyServices -Fixture $fixture -SkipV2
    [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":1,"loopback":0,"lan":1}}' } })
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-NotMatch $run.Text 'LAN からの接続がまだありません'
}

Invoke-TestCase "missing-pwsh-exits-1-without-falling-back" {
    # pwsh は起動時に自分の場所を PATH へ足すので、PATH を削っても再現できない。探す名前を差し替える。
    $fixture = New-StartFixture
    $overrides = Get-Content -LiteralPath $fixture.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides["pwsh_command"] = "aibyss-no-such-pwsh"
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $fixture.OverridesPath -Encoding UTF8

    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture)
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] pwsh'
    Assert-Match $run.Text '5\.1'
    Assert-NotMatch $run.Text '起動完了'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "先へ進まない"
}

function New-WindowRecordingCopy {
    <#
    .SYNOPSIS
        窓を開く代わりに引数を記録する start-services.ps1 の写しを作る。

    .DESCRIPTION
        WHY: 窓を開く経路は起動の本体なのに、サービスが動いているときと -DryRun では通らない。ここを通さないと、
        C2 の窓で V2 のスクリプトを開くような配線の誤りに、実際に起動するまで気づけない。本物の窓は開けないので、
        写しの中で同じ名前の関数を定義して Start-Process を隠す（PowerShell はコマンドレットより関数を先に探す）。
        記録の先は環境変数 AIBYSS_TEST_WINDOW_LOG で受け取る。

    .OUTPUTS
        string（写しのパス）
    #>
    $scriptsDir = Join-Path (Join-Path (New-TestSandbox) "aibyss-workspace") "scripts"
    New-Item -ItemType Directory -Force -Path $scriptsDir | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "lib") -Destination $scriptsDir -Recurse

    $text = [System.IO.File]::ReadAllText($script:StartScript)
    $anchor = '$ErrorActionPreference = "Stop"'
    if (-not $text.Contains($anchor)) {
        throw "写しの書き換えの対象が見つかりません: $anchor"
    }
    $recorder = 'function Start-Process { param($FilePath, $ArgumentList) Add-Content -LiteralPath $env:AIBYSS_TEST_WINDOW_LOG -Value (@((Split-Path -Leaf $FilePath)) + $ArgumentList -join " ") -Encoding UTF8 }'
    $copyPath = Join-Path $scriptsDir "start-services.ps1"
    [System.IO.File]::WriteAllText($copyPath, $text.Replace($anchor, "$recorder`n$anchor"), [System.Text.UTF8Encoding]::new($false))
    return $copyPath
}

function Read-RecordedWindow {
    <#
    .SYNOPSIS
        New-WindowRecordingCopy の記録から、開いたコマンドと窓のタイトルとスクリプトを読む。

    .PARAMETER LogPath
        記録のパス。

    .OUTPUTS
        PSCustomObject（Command, Title, Script）の配列。窓を 1 つも開いていなければ空
    #>
    param([Parameter(Mandatory)][string]$LogPath)

    if (-not (Test-Path -LiteralPath $LogPath)) {
        return @()
    }
    return @(Get-Content -LiteralPath $LogPath -Encoding UTF8 | ForEach-Object {
        $fields = @($_ -split ' ')
        $encoded = $fields[[array]::IndexOf($fields, "-EncodedCommand") + 1]
        $decoded = [System.Text.Encoding]::Unicode.GetString([Convert]::FromBase64String($encoded))
        # WHY: 窓の pwsh が読むのと同じ構文解析にかける。正規表現だと、' を含むパスで読み違える。
        $errors = $null
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($decoded, [ref]$null, [ref]$errors)
        Assert-Equal 0 @($errors).Count "構文エラー: $decoded"
        $values = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.StringConstantExpressionAst] -and $node.StringConstantType -eq "SingleQuoted" }, $true) | ForEach-Object { $_.Value })
        [pscustomobject]@{ Command = $fields[0]; Title = $values[0]; Script = $values[1] }
    })
}

function Invoke-RecordedStart {
    <#
    .SYNOPSIS
        窓を開く代わりに記録する写しで start-services.ps1 を流す。

    .DESCRIPTION
        WHY: 窓を開かないことを確かめるテストは、壊れると本物の窓を開いてしまう。写しなら記録が残るだけで済む。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER Arguments
        追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Windows）
    #>
    param($Fixture, [string[]]$Arguments = @())
    $logPath = Join-Path $Fixture.Dir "windows-$([guid]::NewGuid().ToString('N').Substring(0, 8)).log"
    $scenario = New-FakeToolScenario -Directory $Fixture.Dir -Rules @{
        docker = (Get-HealthyDockerRule -Fixture $Fixture)
        netsh  = @(@{ match = "excludedportrange"; stdout = "" })
    }
    $environment = Get-FakeToolEnvironment -Scenario $scenario -Extra @{ AIBYSS_TEST_WINDOW_LOG = $logPath }
    $result = Invoke-ChildScript -ScriptPath (New-WindowRecordingCopy) -Environment $environment -Arguments (@("-OverridesPath", $Fixture.OverridesPath) + $Arguments)
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)"; Windows = @(Read-RecordedWindow -LogPath $logPath) }
}

Invoke-TestCase "missing-env-file-does-not-skip-the-running-services-of-the-other-mode" {
    # .env.dev がないと、dev のポートとストリームは .env の値へ読み替わり、動いている prod のプロセスと一致する。
    # スキップすると「起動完了 (dev モード)」と言ったまま、本番のサービスを dev として使ってしまう。
    $fixture = New-StartFixture -PortsInEnvFiles -OmitC2DevEnv -OmitV2DevEnv
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $run = Invoke-RecordedStart -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] C2: 起動に要るファイルがありません: .*\.env\.dev'
    Assert-Match $run.Text '\[FAIL\] V2: 起動に要るファイルがありません: .*\.env\.dev'
    Assert-NotMatch $run.Text '/health が 200 のためスキップ'
    Assert-NotMatch $run.Text '起動完了'
    Assert-Equal 0 $run.Windows.Count "窓を開かない"
}

function Set-ServiceEnvFile {
    <#
    .SYNOPSIS
        偽のリポジトリの環境ファイルを書き直す。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER Repo
        リポジトリの名前。

    .PARAMETER Name
        ファイルの名前（.env, .env.dev）。

    .PARAMETER Lines
        書く行。
    #>
    param($Fixture, [string]$Repo, [string]$Name, [string[]]$Lines)
    Set-Content -LiteralPath (Join-Path (Join-Path $Fixture.RepoRoot $Repo) $Name) -Value $Lines -Encoding UTF8
}

function Start-FakeV2OnStream {
    <#
    .SYNOPSIS
        指定のストリームを読む偽の V2 を立てる。

    .PARAMETER Fixture
        New-StartFixture の結果。

    .PARAMETER Stream
        V2 の /health が返すストリーム。
    #>
    param($Fixture, [string]$Stream)
    [void](Start-FakeHttpServer -Port $Fixture.Ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = "{`"status`":`"ok`",`"stream`":`"$Stream`",`"ws_clients`":{`"total`":0,`"loopback`":0,`"lan`":0}}" } })
}

Invoke-TestCase "dev-with-a-v2-env-dev-without-the-line-is-listed" {
    # .env.dev に行がないと、V2 は .env の本番のストリームを読む。期待の値も同じ設定から読むので、
    # 動いている V2 との照合は一致してしまい、起動完了と言う。
    $fixture = New-StartFixture
    Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-nautilus-v2" -Name ".env.dev" -Lines @("# REDIS_STREAM_KEY の行がない")
    Start-HealthyServices -Fixture $fixture -SkipV2
    Start-FakeV2OnStream -Fixture $fixture -Stream "aibyss:events"
    $run = Invoke-RecordedStart -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: dev の REDIS_STREAM_KEY が本番の aibyss:events です'
    Assert-Match $run.Text 'run_dev\.ps1'
    Assert-Match $run.Text 'aibyss-nautilus-v2 の \.env\.dev に REDIS_STREAM_KEY=aibyss:events-dev を書いて'
    Assert-NotMatch $run.Text '\[FAIL\] C2' "C2 は正しい"
    Assert-NotMatch $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
    Assert-NotMatch $run.Text '起動完了'
    Assert-Equal 0 $run.Windows.Count "窓を開かない"
}

Invoke-TestCase "dev-without-any-stream-setting-is-listed-without-opening-a-window" {
    # 未設定は本番のストリームへ向く。run スクリプトが窓の中で止まるのを、上限まで待たない。
    $fixture = New-StartFixture
    Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-nautilus-v2" -Name ".env" -Lines @("# REDIS_STREAM_KEY の行がない")
    Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-nautilus-v2" -Name ".env.dev" -Lines @("# REDIS_STREAM_KEY の行がない")
    Start-HealthyServices -Fixture $fixture -SkipV2
    $run = Invoke-RecordedStart -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: dev の REDIS_STREAM_KEY が未設定です'
    Assert-NotMatch $run.Text '秒待っても'
    Assert-Equal 0 $run.Windows.Count "窓を開かない"
}

Invoke-TestCase "prod-with-a-dev-stream-in-the-v2-env-is-listed-while-v2-runs" {
    # V2 の .env が dev の値だと、動いている dev の V2 と照合が一致して「起動完了 (prod モード)」と言う。
    # 本番の字幕は出ないまま、V2 が止まっていれば run_prod.ps1 が拒否するので、動いているかどうかで判定が逆になる。
    $fixture = New-StartFixture -V2EnvLines @("REDIS_STREAM_KEY=aibyss:events-dev")
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    Start-FakeV2OnStream -Fixture $fixture -Stream "aibyss:events-dev"
    $run = Invoke-RecordedStart -Fixture $fixture -Arguments @("-Mode", "prod")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: prod の REDIS_STREAM_KEY が dev の aibyss:events-dev です'
    Assert-Match $run.Text 'run_prod\.ps1'
    Assert-Match $run.Text 'aibyss-nautilus-v2 の \.env を REDIS_STREAM_KEY=aibyss:events へ直して'
    Assert-NotMatch $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
    Assert-NotMatch $run.Text '起動完了'
    Assert-Equal 0 $run.Windows.Count "窓を開かない"
}

Invoke-TestCase "prod-with-a-dev-stream-in-the-v2-env-is-listed-by-dry-run" {
    # -DryRun が問題なしと言うと、本番の起動は run_prod.ps1 の拒否で 60 秒後に赤くなる。
    $fixture = New-StartFixture -V2EnvLines @("REDIS_STREAM_KEY=aibyss:events-dev")
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: prod の REDIS_STREAM_KEY が dev の aibyss:events-dev です'
    Assert-Match $run.Text '判定: 問題があります'
    Assert-NotMatch $run.Text '\[dry-run\] V2 の窓'
}

Invoke-TestCase "prod-with-an-empty-stream-in-the-v2-env-is-listed" {
    # 空の値は既定へ戻らず、空の名前のストリームを読むので、本番の字幕が 1 つも出ない。
    $fixture = New-StartFixture -V2EnvLines @("REDIS_STREAM_KEY=")
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: prod の REDIS_STREAM_KEY が空です'
    Assert-NotMatch $run.Text '\[dry-run\] V2 の窓'
}

Invoke-TestCase "prod-without-a-stream-line-is-allowed" {
    # 未設定は既定の本番へ向くので、prod では正しい。
    $fixture = New-StartFixture
    Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-nautilus-v2" -Name ".env" -Lines @("# REDIS_STREAM_KEY の行がない")
    Start-HealthyServices -Fixture $fixture -C2Port $fixture.Ports.C2Prod -Stream "aibyss:events"
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "スキップ \(port $($fixture.Ports.V2)\)"
}

Invoke-TestCase "dev-with-the-dev-stream-in-both-v2-env-files-stays-green" {
    # V2 は .env も dev の値でよい。prod の設定と比べると、この正しい dev を赤くしてしまう。
    $fixture = New-StartFixture -V2EnvLines @("REDIS_STREAM_KEY=aibyss:events-dev")
    Start-HealthyServices -Fixture $fixture
    $run = Invoke-RecordedStart -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '起動完了 \(dev モード\)'
    Assert-Equal 0 $run.Windows.Count "動いているので窓を開かない"
}

Invoke-TestCase "custom-stream-names-pass-in-both-modes" {
    $dev = New-StartFixture -V2EnvDevLines @("REDIS_STREAM_KEY=x:custom-dev")
    Start-HealthyServices -Fixture $dev -SkipV2
    Start-FakeV2OnStream -Fixture $dev -Stream "x:custom-dev"
    $devRun = Invoke-StartServices -Fixture $dev -DockerRules (Get-HealthyDockerRule -Fixture $dev) -Arguments @("-DryRun")
    Assert-Equal 0 $devRun.ExitCode $devRun.Text
    Assert-Match $devRun.Text "スキップ \(port $($dev.Ports.V2)\)"

    $prod = New-StartFixture -V2EnvLines @("REDIS_STREAM_KEY=x:custom-prod")
    Start-HealthyServices -Fixture $prod -C2Port $prod.Ports.C2Prod -Stream "aibyss:events" -SkipV2
    Start-FakeV2OnStream -Fixture $prod -Stream "x:custom-prod"
    $prodRun = Invoke-StartServices -Fixture $prod -DockerRules (Get-HealthyDockerRule -Fixture $prod) -Arguments @("-Mode", "prod", "-DryRun")
    Assert-Equal 0 $prodRun.ExitCode $prodRun.Text
    Assert-Match $prodRun.Text "スキップ \(port $($prod.Ports.V2)\)"
}

Invoke-TestCase "c2-stream-setting-is-checked-too" {
    $dev = New-StartFixture
    Set-ServiceEnvFile -Fixture $dev -Repo "aibyss-coral-chronicle" -Name ".env.dev" -Lines @("REDIS_STREAM_KEY=aibyss:events")
    Start-HealthyServices -Fixture $dev -SkipC2
    [void](Start-FakeHttpServer -Port $dev.Ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","last_read_age_sec":1.0}' } })
    $devRun = Invoke-RecordedStart -Fixture $dev
    Assert-Equal 1 $devRun.ExitCode $devRun.Text
    Assert-Match $devRun.Text '\[FAIL\] C2: dev の REDIS_STREAM_KEY が本番の aibyss:events です'
    Assert-Match $devRun.Text 'aibyss-coral-chronicle の \.env\.dev に'
    Assert-NotMatch $devRun.Text '\[FAIL\] V2' "V2 は正しい"
    Assert-Equal 0 $devRun.Windows.Count "窓を開かない"

    $prod = New-StartFixture
    Set-ServiceEnvFile -Fixture $prod -Repo "aibyss-coral-chronicle" -Name ".env" -Lines @("REDIS_STREAM_KEY=aibyss:events-dev")
    Start-HealthyServices -Fixture $prod -C2Port $prod.Ports.C2Prod -Stream "aibyss:events-dev" -SkipV2
    Start-FakeV2OnStream -Fixture $prod -Stream "aibyss:events"
    $prodRun = Invoke-RecordedStart -Fixture $prod -Arguments @("-Mode", "prod")
    Assert-Equal 1 $prodRun.ExitCode $prodRun.Text
    Assert-Match $prodRun.Text '\[FAIL\] C2: prod の REDIS_STREAM_KEY が dev の aibyss:events-dev です'
    Assert-Match $prodRun.Text 'aibyss-coral-chronicle の \.env を'
    Assert-NotMatch $prodRun.Text '\[FAIL\] V2' "V2 は正しい"
    Assert-Equal 0 $prodRun.Windows.Count "窓を開かない"
}

Invoke-TestCase "each-service-is-compared-with-its-own-env-file" {
    # 実効の値はサービスごとに違うことがある。別のサービスの設定と比べると、嘘の赤か嘘の緑になる。
    foreach ($case in @(
        @{ Mode = "dev"; File = ".env.dev"; C2 = "x:c2-dev"; V2 = "x:v2-dev" },
        @{ Mode = "prod"; File = ".env"; C2 = "x:c2-prod"; V2 = "x:v2-prod" }
    )) {
        $fixture = New-StartFixture
        Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-coral-chronicle" -Name $case.File -Lines @("REDIS_STREAM_KEY=$($case.C2)")
        Set-ServiceEnvFile -Fixture $fixture -Repo "aibyss-nautilus-v2" -Name $case.File -Lines @("REDIS_STREAM_KEY=$($case.V2)")
        $c2Port = if ($case.Mode -eq "dev") { $fixture.Ports.C2Dev } else { $fixture.Ports.C2Prod }
        Start-HealthyServices -Fixture $fixture -C2Port $c2Port -Stream $case.C2 -SkipV2
        Start-FakeV2OnStream -Fixture $fixture -Stream $case.V2
        $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-Mode", $case.Mode, "-DryRun")
        Assert-Equal 0 $run.ExitCode "$($case.Mode) $($run.Text)"
        Assert-Match $run.Text "スキップ \(port $c2Port\)" $case.Mode
        Assert-Match $run.Text "スキップ \(port $($fixture.Ports.V2)\)" $case.Mode
    }
}

Invoke-TestCase "v2-host-and-stream-problems-are-both-listed" {
    # 直して流し直すたびに次の失敗に出会わないよう、まとめて出す。
    $fixture = New-StartFixture -V2EnvDevLines @("V2_HUD_HOST=::1", "REDIS_STREAM_KEY=")
    Start-HealthyServices -Fixture $fixture -SkipV2
    $run = Invoke-StartServices -Fixture $fixture -DockerRules (Get-HealthyDockerRule -Fixture $fixture) -Arguments @("-DryRun")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*IPv4 のアドレスを書いてください'
    Assert-Match $run.Text '\[FAIL\] V2: dev の REDIS_STREAM_KEY が空です'
    Assert-NotMatch $run.Text '\[dry-run\] V2 の窓'
}

Invoke-TestCase "each-window-opens-the-script-of-its-service-and-mode" {
    # C2 と V2 と irodori が動いていないときの起動。窓は記録だけで開かないので、どのサービスも上限まで待って赤くなる。
    foreach ($mode in @("dev", "prod")) {
        $fixture = New-StartFixture
        Start-HealthyServices -Fixture $fixture -SkipC2 -SkipV2
        $logPath = Join-Path $fixture.Dir "windows.log"
        $scenario = New-FakeToolScenario -Directory $fixture.Dir -Rules @{
            docker = (Get-HealthyDockerRule -Fixture $fixture)
            netsh  = @(@{ match = "excludedportrange"; stdout = "" })
        }
        $environment = Get-FakeToolEnvironment -Scenario $scenario -Extra @{ AIBYSS_TEST_WINDOW_LOG = $logPath }
        $result = Invoke-ChildScript -ScriptPath (New-WindowRecordingCopy) -Environment $environment `
            -Arguments @("-OverridesPath", $fixture.OverridesPath, "-Mode", $mode, "-Irodori")
        $text = "$($result.StdOut)`n$($result.StdErr)"
        Assert-Equal 1 $result.ExitCode $text
        Assert-NotMatch $text '起動完了'

        $windows = @(Read-RecordedWindow -LogPath $logPath)
        Assert-Equal 3 $windows.Count "$mode $text"
        $expected = @(
            @{ Title = "aibyss-irodori-$mode"; Script = "aibyss-lab-lounge\scripts\run_irodori_sidecar.ps1" },
            @{ Title = "aibyss-c2-$mode"; Script = "aibyss-coral-chronicle\scripts\run_$mode.ps1" },
            @{ Title = "aibyss-v2-$mode"; Script = "aibyss-nautilus-v2\scripts\run_$mode.ps1" }
        )
        for ($i = 0; $i -lt 3; $i++) {
            # 窓は pwsh で開く。Windows PowerShell 5.1 だと、呼び先のスクリプトを読めずに窓の中で落ちる。
            Assert-Match $windows[$i].Command '^pwsh(\.exe)?$'
            # stop-services はこのタイトルで窓を見つける。
            Assert-Equal $expected[$i].Title $windows[$i].Title
            Assert-Equal (Join-Path $fixture.RepoRoot $expected[$i].Script) $windows[$i].Script
        }
    }
}

Invoke-TestCase "windows-powershell-does-not-run-the-script" {
    # 5.1 で流しても、途中まで動いて実サービスへ触ることはない。
    $windowsPowerShell = Get-Command "powershell.exe" -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($windowsPowerShell) {
        $fixture = New-StartFixture
        $scenario = New-FakeToolScenario -Directory $fixture.Dir -Rules @{ docker = (Get-HealthyDockerRule -Fixture $fixture) }
        $result = Invoke-NativeCapture -FilePath $windowsPowerShell.Source -ArgumentList @(
            "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", $script:StartScript, "-DryRun", "-OverridesPath", $fixture.OverridesPath
        ) -Environment (Get-FakeToolEnvironment -Scenario $scenario)
        Assert-True ($result.ExitCode -ne 0) "exit $($result.ExitCode)"
        Assert-Equal 0 @(Read-FakeToolCalls -Scenario $scenario).Count "docker へ進まない"
    }
}

Complete-TestFile -ResultPath $ResultPath
