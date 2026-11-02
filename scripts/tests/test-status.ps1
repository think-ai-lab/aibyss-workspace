# status.ps1 と、Redis を読む部品のテスト。Redis へは接続しない（redis-cli の出力は偽の docker が返す）。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("redis")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$script:StatusScript = Join-Path $script:ScriptsDir "status.ps1"

# WHY: Redis の許可リストの呼び出しが壊れると、このプロセスから docker が呼ばれる。テストの土台の
#      「実サービスには触らない」が検査対象の健全さに頼らないよう、最初から偽物へ向けておく。
$realPath = $env:PATH
$env:PATH = "$script:FakeToolsDir;$realPath"

$groupsTwo = "name`ncg-c2-prod`nconsumers`n1`npending`n0`nlast-delivered-id`n1700000000000-0`nentries-read`n42`nlag`n3`nname`ncg-v2`nconsumers`n1`npending`n2`nlast-delivered-id`n1700000000000-0`nentries-read`n45`nlag`n0`n"

# ─── 許可リスト ───────────────────────────────────────────────

Invoke-TestCase "allowed-redis-commands-pass" {
    Assert-RedisCommandAllowed -Command @("INFO", "server")
    Assert-RedisCommandAllowed -Command @("XLEN", "aibyss:events")
    Assert-RedisCommandAllowed -Command @("XINFO", "GROUPS", "aibyss:events")
    Assert-RedisCommandAllowed -Command @("xinfo", "groups", "aibyss:events-dev")
}

Invoke-TestCase "forbidden-redis-commands-are-refused" {
    # 実発話や端末名が出るものは流せない。
    $forbidden = @(
        @("XRANGE", "aibyss:events", "-", "+"),
        @("XREVRANGE", "aibyss:events", "+", "-"),
        @("XREAD", "STREAMS", "aibyss:events", "0"),
        @("XREADGROUP", "GROUP", "g", "c", "STREAMS", "aibyss:events", ">"),
        @("XINFO", "STREAM", "aibyss:events"),
        @("XINFO", "CONSUMERS", "aibyss:events", "cg-c2"),
        @("MONITOR"),
        @("CONFIG", "GET", "*"),
        @("CLIENT", "LIST"),
        @("INFO"),
        @("INFO", "clients"),
        @("INFO", "everything"),
        @("KEYS", "*"),
        @("FLUSHALL")
    )
    foreach ($command in $forbidden) {
        Assert-Throws { Assert-RedisCommandAllowed -Command $command } "流してはいけない: $($command -join ' ')"
    }
}

Invoke-TestCase "invoke-refuses-before-calling-docker" {
    # 作業ディレクトリは compose ファイルのない場所にする（万一呼ばれても redis のサービスが見つからない）。
    $sandbox = New-TestSandbox
    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ docker = @() }
    $env:FAKE_TOOL_SCENARIO = $scenario.ScenarioPath
    Assert-Throws { Invoke-RedisReadOnly -Command @("XRANGE", "aibyss:events", "-", "+") -WorkingDirectory $sandbox }
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $scenario).Count "docker を呼ばない"
}

# ─── 出力の読み取り ───────────────────────────────────────────

Invoke-TestCase "info-reads-only-the-version" {
    $text = "# Server`r`nredis_version:7.4.12`r`nredis_git_sha1:00000000`r`nos:Linux 6.6`r`n"
    Assert-Equal "7.4.12" (ConvertFrom-RedisInfoVersion -Text $text)
    Assert-Equal $null (ConvertFrom-RedisInfoVersion -Text "")
}

Invoke-TestCase "xinfo-groups-reads-each-group" {
    $groups = @(ConvertFrom-XInfoGroups -Text $groupsTwo)
    Assert-Equal 2 $groups.Count
    Assert-Equal "cg-c2-prod" $groups[0].Name
    Assert-Equal 3 $groups[0].Lag
    Assert-Equal 0 $groups[0].Pending
    Assert-Equal 1 $groups[0].Consumers
    Assert-Equal "cg-v2" $groups[1].Name
    Assert-Equal 0 $groups[1].Lag
    Assert-Equal 2 $groups[1].Pending
}

Invoke-TestCase "xinfo-groups-nil-lag-is-unknown" {
    # nil は --raw だと空行になる。行がずれないこと。
    $text = "name`ncg-c2`nconsumers`n1`npending`n0`nlast-delivered-id`n1-0`nentries-read`n`nlag`n`nname`ncg-v2`nconsumers`n2`npending`n5`nlast-delivered-id`n1-0`nentries-read`n1`nlag`n7`n"
    $groups = @(ConvertFrom-XInfoGroups -Text $text)
    Assert-Equal 2 $groups.Count
    Assert-Equal $null $groups[0].Lag
    Assert-Equal "cg-v2" $groups[1].Name
    Assert-Equal 7 $groups[1].Lag
    Assert-Equal 5 $groups[1].Pending
}

Invoke-TestCase "xinfo-groups-missing-stream-is-empty" {
    Assert-Equal 0 @(ConvertFrom-XInfoGroups -Text "ERR no such key`n").Count
    Assert-Equal 0 @(ConvertFrom-XInfoGroups -Text "").Count
}

Invoke-TestCase "redis-integer-reads-digits-only" {
    Assert-Equal 123 (ConvertFrom-RedisInteger -Text "123`r`n")
    Assert-Equal $null (ConvertFrom-RedisInteger -Text "ERR wrong")
    Assert-Equal $null (ConvertFrom-RedisInteger -Text "")
}

# ─── status.ps1 全体 ──────────────────────────────────────────

function Invoke-StatusScript {
    <#
    .SYNOPSIS
        偽のコマンドとポートの差し替えで status.ps1 を流す。

    .PARAMETER DockerRules
        docker の振る舞い。

    .PARAMETER Ports
        ポートの差し替え。

    .PARAMETER DefaultPorts
        既定のポートの差し替え（.env に書かれていないときに使う）。

    .PARAMETER V2EnvLines
        V2 の .env に足す行。

    .PARAMETER V2EnvDevLines
        V2 の .env.dev に足す行。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Scenario）
    #>
    param([hashtable[]]$DockerRules, [hashtable]$Ports, [hashtable]$DefaultPorts = @{}, [string[]]$V2EnvLines = @(), [string[]]$V2EnvDevLines = @())

    $sandbox = New-TestSandbox
    $repoRoot = Join-Path $sandbox "repos"
    $v2Dir = Join-Path $repoRoot "aibyss-nautilus-v2"
    # 実物と同じく、.env は本番、.env.dev は dev のストリームを読む。
    foreach ($serviceDir in @($v2Dir, (Join-Path $repoRoot "aibyss-coral-chronicle"))) {
        New-Item -ItemType Directory -Force -Path $serviceDir | Out-Null
        Set-Content -LiteralPath (Join-Path $serviceDir ".env") -Value "REDIS_STREAM_KEY=aibyss:events" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $serviceDir ".env.dev") -Value "REDIS_STREAM_KEY=aibyss:events-dev" -Encoding UTF8
    }
    if ($V2EnvLines.Count -gt 0) {
        Add-Content -LiteralPath (Join-Path $v2Dir ".env") -Value $V2EnvLines -Encoding UTF8
    }
    if ($V2EnvDevLines.Count -gt 0) {
        Add-Content -LiteralPath (Join-Path $v2Dir ".env.dev") -Value $V2EnvDevLines -Encoding UTF8
    }
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $repoRoot; ports = $Ports; default_ports = $DefaultPorts; connect_timeout_ms = 300 } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8

    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ docker = $DockerRules }
    $result = Invoke-ChildScript -ScriptPath $script:StatusScript -Environment (Get-FakeToolEnvironment -Scenario $scenario) -Arguments @("-OverridesPath", $overridesPath)
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)"; Scenario = $scenario }
}

function New-StatusPorts {
    <#
    .SYNOPSIS
        全部が空きのポートの組を作る。

    .OUTPUTS
        hashtable
    #>
    return @{
        Redis = Get-FreeTcpPort; Voicevox = Get-FreeTcpPort; C2Dev = Get-FreeTcpPort
        C2Prod = Get-FreeTcpPort; V2 = Get-FreeTcpPort; Irodori = Get-FreeTcpPort
    }
}

$healthyRedisRules = @(
    @{ match = "INFO server"; stdout = "redis_version:7.4.12`nos:SECRET-OS-LINE`n" },
    @{ match = "XLEN aibyss:events-dev"; stdout = "11`n" },
    @{ match = "XLEN aibyss:events"; stdout = "22`n" },
    @{ match = "XINFO GROUPS aibyss:events-dev"; stdout = "name`ncg-c2-dev`nconsumers`n1`npending`n0`nlast-delivered-id`n1-0`nentries-read`n1`nlag`n0`n" },
    @{ match = "XINFO GROUPS aibyss:events"; stdout = $groupsTwo },
    @{ match = "^ps --format"; stdout = "  aibyss-workspace-redis-1: Up 2 hours`n  other: Up 1 hour`n" }
)

Invoke-TestCase "status-shows-health-clients-and-redis" {
    $ports = New-StatusPorts
    [void](Start-FakeTcpListener -Port $ports.Redis)
    [void](Start-FakeHttpServer -Port $ports.Voicevox -Routes @{ "/version" = @{ Status = 200; Body = '"0.26.0"' } })
    [void](Start-FakeHttpServer -Port $ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":1.5}' } })
    [void](Start-FakeHttpServer -Port $ports.C2Prod -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events","reason":"consumer_stale","last_read_age_sec":30.5}' } })
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":3,"loopback":1,"lan":2}}' } })

    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'C2 \(dev\)\s+port \d+\s*: 正常 \(最後の読み取り 1\.5 秒前\) stream=aibyss:events-dev'
    Assert-Match $run.Text 'C2 \(prod\)\s+port \d+\s*: 異常'
    Assert-Match $run.Text 'consumer_stale'
    Assert-Match $run.Text 'V2 HUD\s+port \d+\s*: 正常 stream=aibyss:events-dev \(dev の設定と一致\)'
    Assert-Match $run.Text 'OBS などからの接続 : 2 件 \(同じ機械から 1 件\)'
    Assert-Match $run.Text 'VOICEVOX\s+port \d+\s*: 起動 \(0\.26\.0\)'
    Assert-Match $run.Text 'irodori-TTS\s+port \d+\s*: 停止'
    Assert-Match $run.Text 'redis_version : 7\.4\.12'
    Assert-Match $run.Text 'aibyss:events : XLEN 22'
    Assert-Match $run.Text 'aibyss:events-dev : XLEN 11'
    Assert-Match $run.Text 'cg-c2-prod\s+lag 3'
    Assert-Match $run.Text 'cg-v2\s+lag 0'
    Assert-Match $run.Text 'cg-c2-dev\s+lag 0'
    Assert-Match $run.Text 'aibyss-workspace-redis-1: Up 2 hours'
    Assert-NotMatch $run.Text 'other: Up'
    Assert-NotMatch $run.Text 'SECRET-OS-LINE' "INFO server は版だけを出す"
}

Invoke-TestCase "status-only-runs-allowed-redis-commands" {
    $ports = New-StatusPorts
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    $execCalls = @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match 'redis-cli' })
    Assert-Equal 5 $execCalls.Count "INFO 1 回、ストリームごとに XLEN と XINFO GROUPS"
    foreach ($call in $execCalls) {
        Assert-Match $call.joined '^compose exec -T redis redis-cli --raw (INFO server|XLEN aibyss:events(-dev)?|XINFO GROUPS aibyss:events(-dev)?)$'
        # compose ファイルのある場所で流す。他の場所では redis のサービスが見つからない。
        Assert-Equal (Split-Path -Parent $script:ScriptsDir) $call.cwd
    }
}

Invoke-TestCase "status-v2-degraded-and-stopped-c2" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events-dev","redis":{"sub":false,"pub":true},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Equal 0 $run.ExitCode
    Assert-Match $run.Text 'V2 HUD\s+port \d+\s*: 異常'
    Assert-Match $run.Text 'redis\.sub=false'
    Assert-Match $run.Text 'consumer=stopped'
    Assert-Match $run.Text 'C2 \(dev\)\s+port \d+\s*: 停止'
}

Invoke-TestCase "status-old-process-without-health-is-abnormal" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.C2Dev -Routes @{})
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Match $run.Text 'C2 \(dev\)\s+port \d+\s*: 異常'
    Assert-Match $run.Text 'HTTP 404'
}

Invoke-TestCase "status-c2-on-the-other-stream-is-abnormal" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.C2Prod -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":1.0}' } })
    [void](Start-FakeHttpServer -Port $ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","last_read_age_sec":1.0}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Match $run.Text 'C2 \(prod\)\s+port \d+\s*: 異常 ※ port \d+ は aibyss:events-dev を読んでいます \(期待: aibyss:events\)'
    Assert-Match $run.Text 'C2 \(dev\)\s+port \d+\s*: 異常 ※ .*古いプロセス'
}

Invoke-TestCase "status-v2-says-which-setting-it-matches" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Match $run.Text 'V2 HUD\s+port \d+\s*: 正常 stream=aibyss:events \(prod の設定と一致\)'
}

Invoke-TestCase "status-compares-each-service-with-its-own-env-file" {
    # 実効の値はサービスごとに違うことがある。別のサービスの設定と比べると、嘘の赤か嘘の緑になる。
    foreach ($case in @(@{ Mode = "prod"; Stream = "x:v2-prod" }, @{ Mode = "dev"; Stream = "x:v2-dev" })) {
        $ports = New-StatusPorts
        [void](Start-FakeHttpServer -Port $ports.C2Prod -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","last_read_age_sec":1.0}' } })
        [void](Start-FakeHttpServer -Port $ports.C2Dev -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":1.0}' } })
        [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = "{`"status`":`"ok`",`"stream`":`"$($case.Stream)`",`"ws_clients`":{`"total`":0,`"loopback`":0,`"lan`":0}}" } })
        $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("REDIS_STREAM_KEY=x:v2-prod") -V2EnvDevLines @("REDIS_STREAM_KEY=x:v2-dev")
        Assert-Match $run.Text 'C2 \(prod\)\s+port \d+\s*: 正常' $case.Mode
        Assert-Match $run.Text 'C2 \(dev\)\s+port \d+\s*: 正常' $case.Mode
        Assert-Match $run.Text "V2 HUD\s+port \d+\s*: 正常 stream=$($case.Stream) \($($case.Mode) の設定と一致\)"
    }
}

Invoke-TestCase "status-v2-matching-neither-setting-is-pointed-out" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:other","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Match $run.Text 'V2 HUD\s+port \d+\s*: 正常 stream=aibyss:other ※ dev と prod のどちらの設定とも違います'
}

Invoke-TestCase "status-unreadable-port-is-shown-without-probing" {
    $ports = New-StatusPorts
    # 読めない値を既定のポートへ読み替えると、そのポートの別のサービスを V2 と取り違える。
    # 既定を高位のポートへ差し替えておき、読み替えが起きても実の V2 へは行かないようにする。
    $defaults = @{ V2 = $ports.V2 }
    $ports.Remove("V2")
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -DefaultPorts $defaults -V2EnvLines @("V2_HUD_PORT=not-a-port")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'V2 HUD\s+port \?\s*: 設定が無効 ※ V2_HUD_PORT の値 ''not-a-port'' をポート番号として読めません'
}

Invoke-TestCase "status-no-obs-with-lan-host-is-pointed-out" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":1,"loopback":1,"lan":0}}' } })
    $withHost = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=0.0.0.0")
    Assert-Match $withHost.Text 'OBS などからの接続 : 0 件'
    Assert-Match $withHost.Text 'README の確認手順'

    $withoutHost = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Match $withoutHost.Text 'OBS などからの接続 : 0 件'
    Assert-NotMatch $withoutHost.Text 'README の確認手順' "LAN へ出していないなら指摘しない"
}

Invoke-TestCase "status-loopback-host-is-not-pointed-out" {
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":1,"loopback":1,"lan":0}}' } })
    foreach ($hudHost in @("127.0.0.1", "localhost")) {
        $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=$hudHost")
        Assert-Match $run.Text 'OBS などからの接続 : 0 件'
        Assert-NotMatch $run.Text 'README の確認手順' "[$hudHost] LAN へ出していないなら指摘しない"
    }
}

Invoke-TestCase "status-ipv6-host-is-shown-as-a-setting-problem" {
    $ports = New-StatusPorts
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=::1")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'V2 HUD\s+port \?\s*: 設定が無効 ※ .*IPv4 のアドレスを書いてください'
}

Invoke-TestCase "status-finds-v2-at-the-address-of-prod" {
    # .env と .env.dev でアドレスが違っても、動いている V2 を「停止」と言わない。
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Address "127.0.0.2" -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":1,"loopback":0,"lan":1}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -V2EnvDevLines @("V2_HUD_HOST=127.0.0.1")
    Assert-Match $run.Text 'V2 HUD\s+port \d+\s*: 正常 stream=aibyss:events \(prod の設定と一致\)'
    Assert-Match $run.Text 'OBS などからの接続 : 1 件'
    Assert-NotMatch $run.Text 'V2 HUD\s+port \d+\s*: 停止'
}

Invoke-TestCase "status-finds-v2-at-the-port-of-prod" {
    $ports = New-StatusPorts
    $prodPort = $ports.V2
    $devPort = Get-FreeTcpPort
    $defaults = @{ V2 = Get-FreeTcpPort }
    $ports.Remove("V2")
    [void](Start-FakeHttpServer -Port $prodPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -DefaultPorts $defaults -V2EnvLines @("V2_HUD_PORT=$prodPort") -V2EnvDevLines @("V2_HUD_PORT=$devPort")
    Assert-Match $run.Text "V2 HUD\s+port $prodPort\s*: 正常"
}

Invoke-TestCase "status-shows-every-v2-that-connects" {
    # dev と prod を別のポートで同時に動かすと、最初に繋がった 1 つだけでは、もう片方が壊れていても見えない。
    $ports = New-StatusPorts
    $prodPort = $ports.V2
    $devPort = Get-FreeTcpPort
    $defaults = @{ V2 = Get-FreeTcpPort }
    $ports.Remove("V2")
    [void](Start-FakeHttpServer -Port $prodPort -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","stream":"aibyss:events","redis":{"sub":false,"pub":false},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    [void](Start-FakeHttpServer -Port $devPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -DefaultPorts $defaults -V2EnvLines @("V2_HUD_PORT=$prodPort") -V2EnvDevLines @("V2_HUD_PORT=$devPort")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "V2 HUD\s+port $devPort\s*: 正常 stream=aibyss:events-dev \(dev の設定と一致\)"
    Assert-Match $run.Text "V2 HUD\s+port $prodPort\s*: 異常 ※ .*consumer=stopped"
}

Invoke-TestCase "status-shows-one-line-when-the-settings-point-at-the-same-v2" {
    # dev と prod で URL が同じなら、同じプロセスを 2 回表示しない。
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports
    Assert-Equal 1 ([regex]::Matches($run.Text, 'V2 HUD\s+port')).Count $run.Text
    Assert-Equal 1 ([regex]::Matches($run.Text, 'OBS などからの接続')).Count $run.Text
}

Invoke-TestCase "status-points-out-obs-for-a-lan-candidate-that-is-not-the-first" {
    # dev（loopback）が先に繋がっても、LAN へ出している prod の接続数と案内を落とさない。
    $ports = New-StatusPorts
    $prodPort = $ports.V2
    $devPort = Get-FreeTcpPort
    $defaults = @{ V2 = Get-FreeTcpPort }
    $ports.Remove("V2")
    [void](Start-FakeHttpServer -Port $prodPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":2,"loopback":2,"lan":0}}' } })
    [void](Start-FakeHttpServer -Port $devPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":1,"loopback":1,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -DefaultPorts $defaults -V2EnvLines @("V2_HUD_PORT=$prodPort", "V2_HUD_HOST=0.0.0.0") -V2EnvDevLines @("V2_HUD_PORT=$devPort", "V2_HUD_HOST=127.0.0.1")
    Assert-Match $run.Text 'OBS などからの接続 : 0 件 \(同じ機械から 2 件\)' "prod の接続数"
    Assert-Equal 1 ([regex]::Matches($run.Text, 'README の確認手順')).Count "案内は LAN へ出している prod の分だけ: $($run.Text)"
    # 接続数の行は、その V2 の行のすぐ下に出す。どちらの V2 の数かを読み違えないように。
    Assert-Match $run.Text "V2 HUD\s+port $devPort\s*:[^\n]*\n\s+OBS などからの接続 : 0 件 \(同じ機械から 1 件\)"
    Assert-Match $run.Text "V2 HUD\s+port $prodPort\s*:[^\n]*\n\s+OBS などからの接続 : 0 件 \(同じ機械から 2 件\)"
}

Invoke-TestCase "status-points-out-obs-for-a-lan-candidate-that-is-the-first" {
    $ports = New-StatusPorts
    $prodPort = $ports.V2
    $devPort = Get-FreeTcpPort
    $defaults = @{ V2 = Get-FreeTcpPort }
    $ports.Remove("V2")
    [void](Start-FakeHttpServer -Port $prodPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    [void](Start-FakeHttpServer -Port $devPort -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -DefaultPorts $defaults -V2EnvLines @("V2_HUD_PORT=$prodPort", "V2_HUD_HOST=127.0.0.1") -V2EnvDevLines @("V2_HUD_PORT=$devPort", "V2_HUD_HOST=0.0.0.0")
    Assert-Equal 1 ([regex]::Matches($run.Text, 'README の確認手順')).Count "案内は LAN へ出している dev の分だけ: $($run.Text)"
}

Invoke-TestCase "status-says-stopped-when-no-candidate-connects" {
    $ports = New-StatusPorts
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -V2EnvDevLines @("V2_HUD_HOST=127.0.0.3")
    Assert-Match $run.Text "V2 HUD\s+port $($ports.V2)\s*: 停止"
    Assert-NotMatch $run.Text 'OBS などからの接続'
}

Invoke-TestCase "status-points-out-obs-when-either-setting-is-lan" {
    # どちらのモードで動いているかは接続先からは分からないので、LAN へ出す指定が片方でもあれば案内する。
    $ports = New-StatusPorts
    [void](Start-FakeHttpServer -Port $ports.V2 -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events","ws_clients":{"total":0,"loopback":0,"lan":0}}' } })
    $run = Invoke-StatusScript -DockerRules $healthyRedisRules -Ports $ports -V2EnvLines @("V2_HUD_HOST=0.0.0.0") -V2EnvDevLines @("V2_HUD_HOST=127.0.0.1")
    Assert-Match $run.Text 'README の確認手順'
}

Invoke-TestCase "status-missing-stream-has-no-groups" {
    $ports = New-StatusPorts
    $rules = @(
        @{ match = "INFO server"; stdout = "redis_version:7.4.12`n" },
        @{ match = "XLEN"; stdout = "0`n" },
        @{ match = "XINFO GROUPS"; stdout = "ERR no such key`n"; exit = 1 },
        @{ match = "^ps --format"; stdout = "" }
    )
    $run = Invoke-StatusScript -DockerRules $rules -Ports $ports
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'group なし'
    Assert-Match $run.Text '関連 container なし'
}

Invoke-TestCase "status-redis-down-does-not-crash" {
    $ports = New-StatusPorts
    $rules = @(
        @{ match = "redis-cli"; exit = 1; stderr = "service `"redis`" is not running" },
        @{ match = "^ps --format"; exit = 1 }
    )
    $run = Invoke-StatusScript -DockerRules $rules -Ports $ports
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '読めません'
    Assert-Match $run.Text 'Redis\s+port \d+\s*: 停止'
}

$env:PATH = $realPath
Complete-TestFile -ResultPath $ResultPath
