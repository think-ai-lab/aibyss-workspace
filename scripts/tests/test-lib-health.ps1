# /health と /version の読み取りのテスト。偽の HTTP サーバだけを相手にする。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
. (Join-Path $script:ScriptsDir "lib/health.ps1")

function Get-HealthFromFake {
    <#
    .SYNOPSIS
        偽のサーバを立てて /health を読む。

    .PARAMETER Status
        返す HTTP の状態コード。

    .PARAMETER Body
        返す本文。

    .OUTPUTS
        Get-ServiceHealth の結果
    #>
    param([int]$Status, [string]$Body)
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = $Status; Body = $Body } }
    return Get-ServiceHealth -BaseUrl $server.Url
}

Invoke-TestCase "c2-ok" {
    $health = Get-HealthFromFake 200 '{"status":"ok","last_read_age_sec":1.5}'
    Assert-Equal "ok" $health.State
    Assert-Equal 200 $health.StatusCode
    Assert-Equal 1.5 (Get-JsonProperty -Object $health.Body -Name "last_read_age_sec")
}

Invoke-TestCase "c2-disabled-is-not-ok" {
    Assert-Equal "disabled" (Get-HealthFromFake 200 '{"status":"disabled"}').State
}

Invoke-TestCase "c2-consumer-stopped-is-degraded-with-reason" {
    $health = Get-HealthFromFake 503 '{"status":"degraded","reason":"consumer_stopped","last_read_age_sec":null}'
    Assert-Equal "degraded" $health.State
    $detail = Format-HealthDetail -Health $health
    Assert-Match $detail 'HTTP 503'
    Assert-Match $detail 'reason=consumer_stopped'
    Assert-NotMatch $detail 'last_read_age_sec' "null は表示しない"
}

Invoke-TestCase "c2-consumer-stale-shows-the-age" {
    $health = Get-HealthFromFake 503 '{"status":"degraded","reason":"consumer_stale","last_read_age_sec":12.3}'
    Assert-Match (Format-HealthDetail -Health $health) 'last_read_age_sec=12\.3'
}

Invoke-TestCase "v2-ok-exposes-client-counts" {
    $health = Get-HealthFromFake 200 '{"status":"ok","ws_clients":{"total":3,"loopback":1,"lan":2}}'
    Assert-Equal "ok" $health.State
    $clients = Get-WsClientCount -Health $health
    Assert-Equal 3 $clients.Total
    Assert-Equal 1 $clients.Loopback
    Assert-Equal 2 $clients.Lan
}

Invoke-TestCase "v2-degraded-shows-which-side-failed" {
    $health = Get-HealthFromFake 503 '{"status":"degraded","redis":{"sub":false,"pub":true},"consumer":"stopped","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    Assert-Equal "degraded" $health.State
    $detail = Format-HealthDetail -Health $health
    Assert-Match $detail 'redis\.sub=false'
    Assert-Match $detail 'redis\.pub=true'
    Assert-Match $detail 'consumer=stopped'
}

Invoke-TestCase "detail-shows-the-stream" {
    $health = Get-HealthFromFake 503 '{"status":"degraded","stream":"aibyss:events","reason":"append_failing","last_read_age_sec":0.5}'
    $detail = Format-HealthDetail -Health $health
    Assert-Match $detail 'stream=aibyss:events'
    Assert-Match $detail 'reason=append_failing'
}

Invoke-TestCase "stream-problem-names-the-other-stream" {
    $health = Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events-dev"}'
    $problem = Get-HealthStreamProblem -Health $health -ExpectedStream "aibyss:events" -Port 3200
    Assert-Match $problem 'port 3200 は aibyss:events-dev を読んでいます \(期待: aibyss:events\)'
    Assert-Match $problem '別のモードで動いています'
}

Invoke-TestCase "stream-problem-is-null-when-it-matches" {
    $health = Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events"}'
    Assert-Equal $null (Get-HealthStreamProblem -Health $health -ExpectedStream "aibyss:events" -Port 3200)
}

Invoke-TestCase "stream-problem-compares-exactly" {
    # Redis のキーは大文字と小文字を区別する。
    $health = Get-HealthFromFake 200 '{"status":"ok","stream":"AIBYSS:EVENTS"}'
    Assert-Match (Get-HealthStreamProblem -Health $health -ExpectedStream "aibyss:events" -Port 3200) '別のモード'
}

Invoke-TestCase "stream-problem-ok-without-a-stream-is-an-old-process" {
    # どのストリームを読んでいるか分からないので、動いているとは扱わない。
    $health = Get-HealthFromFake 200 '{"status":"ok"}'
    Assert-Match (Get-HealthStreamProblem -Health $health -ExpectedStream "aibyss:events" -Port 3200) '古いプロセス'
}

Invoke-TestCase "stream-problem-empty-stream-is-a-setting-problem" {
    # REDIS_STREAM_KEY= と書くと、C2 も V2 も既定へ戻らず空の名前のストリームを読み、/health は ok を返す。
    # 古いプロセスと言うと、案内どおり起動し直しても同じ文面が出続ける。
    foreach ($body in @('{"status":"ok","stream":""}', '{"status":"ok","stream":"   "}')) {
        $problem = Get-HealthStreamProblem -Health (Get-HealthFromFake 200 $body) -ExpectedStream "aibyss:events" -Port 3200
        Assert-Match $problem 'port 3200 の REDIS_STREAM_KEY が空です。\.env と \.env\.dev の行を確かめてください' $body
        Assert-NotMatch $problem '古いプロセス' $body
    }
}

Invoke-TestCase "stream-problem-leaves-other-states-to-their-own-message" {
    foreach ($case in @(@(503, '{"status":"degraded","reason":"consumer_stale"}'), @(200, '{"status":"disabled"}'), @(200, '<html>'))) {
        $health = Get-HealthFromFake $case[0] $case[1]
        Assert-Equal $null (Get-HealthStreamProblem -Health $health -ExpectedStream "aibyss:events" -Port 3200) $case[1]
    }
}

Invoke-TestCase "status-line-c2-ok-shows-age-and-stream" {
    $health = Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":1.5}'
    $line = Format-HealthStatusLine -Health $health -Port 8101 -ExpectedStream "aibyss:events-dev"
    Assert-Equal "Green" $line.Color
    Assert-Equal '正常 (最後の読み取り 1.5 秒前) stream=aibyss:events-dev' $line.Text
}

Invoke-TestCase "status-line-c2-on-the-other-stream-is-red" {
    foreach ($body in @(
        '{"status":"ok","stream":"aibyss:events-dev","last_read_age_sec":1.5}',
        '{"status":"disabled","stream":"aibyss:events-dev"}'
    )) {
        $line = Format-HealthStatusLine -Health (Get-HealthFromFake 200 $body) -Port 8100 -ExpectedStream "aibyss:events"
        Assert-Equal "Red" $line.Color $body
        Assert-Match $line.Text '異常'
        Assert-Match $line.Text 'aibyss:events-dev を読んでいます'
    }
}

Invoke-TestCase "status-line-ok-without-a-stream-is-red" {
    $health = Get-HealthFromFake 200 '{"status":"ok","ws_clients":{"total":0,"loopback":0,"lan":0}}'
    $c2 = Format-HealthStatusLine -Health $health -Port 8101 -ExpectedStream "aibyss:events-dev"
    Assert-Equal "Red" $c2.Color
    Assert-Match $c2.Text '古いプロセス'
    $v2 = Format-HealthStatusLine -Health $health -Port 3200 -ModeStreams @{ dev = "aibyss:events-dev"; prod = "aibyss:events" }
    Assert-Equal "Red" $v2.Color
    Assert-Match $v2.Text '古いプロセス'
}

Invoke-TestCase "status-line-empty-stream-says-the-setting-is-empty" {
    foreach ($body in @('{"status":"ok","stream":""}', '{"status":"ok","stream":"   "}')) {
        $health = Get-HealthFromFake 200 $body
        $c2 = Format-HealthStatusLine -Health $health -Port 8101 -ExpectedStream "aibyss:events-dev"
        $v2 = Format-HealthStatusLine -Health $health -Port 3200 -ModeStreams @{ dev = "aibyss:events-dev"; prod = "aibyss:events" }
        foreach ($line in @($c2, $v2)) {
            Assert-Equal "Red" $line.Color $body
            Assert-Match $line.Text 'REDIS_STREAM_KEY が空です' $body
            Assert-NotMatch $line.Text '古いプロセス' $body
        }
    }
}

Invoke-TestCase "status-line-v2-says-which-setting-it-matches" {
    $streams = @{ dev = "aibyss:events-dev"; prod = "aibyss:events" }
    $dev = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events-dev"}') -Port 3200 -ModeStreams $streams
    Assert-Equal "Green" $dev.Color
    Assert-Equal '正常 stream=aibyss:events-dev (dev の設定と一致)' $dev.Text

    $prod = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events"}') -Port 3200 -ModeStreams $streams
    Assert-Equal "Green" $prod.Color
    Assert-Equal '正常 stream=aibyss:events (prod の設定と一致)' $prod.Text

    $both = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:events"}') -Port 3200 -ModeStreams @{ dev = "aibyss:events"; prod = "aibyss:events" }
    Assert-Equal '正常 stream=aibyss:events (dev と prod の設定と一致)' $both.Text
}

Invoke-TestCase "status-line-v2-matching-neither-setting-is-yellow" {
    $line = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok","stream":"aibyss:other"}') -Port 3200 -ModeStreams @{ dev = "aibyss:events-dev"; prod = "aibyss:events" }
    Assert-Equal "Yellow" $line.Color
    Assert-Match $line.Text 'stream=aibyss:other'
    Assert-Match $line.Text 'どちらの設定とも違います'

    # Redis のキーは大文字と小文字を区別するので、綴りが同じでも別のストリーム。一致と出すと嘘の緑になる。
    $otherCase = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok","stream":"AIBYSS:EVENTS"}') -Port 3200 -ModeStreams @{ dev = "aibyss:events-dev"; prod = "aibyss:events" }
    Assert-Equal "Yellow" $otherCase.Color
    Assert-Match $otherCase.Text 'どちらの設定とも違います'
}

Invoke-TestCase "status-line-other-states" {
    $disabled = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"disabled","stream":"aibyss:events"}') -Port 8100 -ExpectedStream "aibyss:events"
    Assert-Equal "Yellow" $disabled.Color
    Assert-Match $disabled.Text 'REDIS_URL'

    $degraded = Format-HealthStatusLine -Health (Get-HealthFromFake 503 '{"status":"degraded","stream":"aibyss:events","reason":"consumer_stale"}') -Port 8100 -ExpectedStream "aibyss:events"
    Assert-Equal "Red" $degraded.Color
    Assert-Match $degraded.Text 'consumer_stale'

    # irodori のように stream のないサービスは、何も比べない。
    $sidecar = Format-HealthStatusLine -Health (Get-HealthFromFake 200 '{"status":"ok"}') -Port 18080
    Assert-Equal "Green" $sidecar.Color
    Assert-Equal '正常' $sidecar.Text
}

Invoke-TestCase "missing-health-route-is-unexpected" {
    # /health のない古いプロセスは、ポートが開いていても動いていると扱わない。
    $server = Start-FakeHttpServer -Routes @{}
    $health = Get-ServiceHealth -BaseUrl $server.Url
    Assert-Equal "unexpected" $health.State
    Assert-Equal 404 $health.StatusCode
}

Invoke-TestCase "non-json-200-is-unexpected" {
    Assert-Equal "unexpected" (Get-HealthFromFake 200 '<html>hello</html>').State
    Assert-Equal "unexpected" (Get-HealthFromFake 200 '').State
    Assert-Equal "unexpected" (Get-HealthFromFake 200 '"ok"').State
}

Invoke-TestCase "503-without-the-contract-is-unexpected" {
    Assert-Equal "unexpected" (Get-HealthFromFake 503 '{"status":"ok"}').State
}

Invoke-TestCase "closed-port-is-unreachable" {
    $health = Get-ServiceHealth -BaseUrl "http://127.0.0.1:$(Get-FreeTcpPort)"
    Assert-Equal "unreachable" $health.State
    Assert-Equal "応答なし" (Format-HealthDetail -Health $health)
}

Invoke-TestCase "wait-returns-the-last-state-after-the-limit" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 503; Body = '{"status":"degraded","reason":"consumer_stale"}' } }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $health = Wait-ServiceHealth -BaseUrl $server.Url -TimeoutSec 1 -PollMs 100
    Assert-Equal "degraded" $health.State
    Assert-True ($watch.Elapsed.TotalSeconds -ge 1) "上限まで待つ"
}

Invoke-TestCase "wait-returns-at-once-when-ok" {
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok"}' } }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-Equal "ok" (Wait-ServiceHealth -BaseUrl $server.Url -TimeoutSec 30).State
    Assert-True ($watch.Elapsed.TotalSeconds -lt 10) "ok なら待たない"
}

Invoke-TestCase "wait-returns-at-once-when-disabled" {
    # REDIS_URL が空なのは設定なので、待っても変わらない。
    $server = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"disabled","stream":"aibyss:events"}' } }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-Equal "disabled" (Wait-ServiceHealth -BaseUrl $server.Url -TimeoutSec 30).State
    Assert-True ($watch.Elapsed.TotalSeconds -lt 10) "disabled なら待たない"
}

Invoke-TestCase "voicevox-version-reads-the-json-string" {
    $server = Start-FakeHttpServer -Routes @{ "/version" = @{ Status = 200; Body = '"0.26.0"' } }
    Assert-Equal "0.26.0" (Get-VoicevoxVersion -BaseUrl $server.Url)
}

Invoke-TestCase "voicevox-version-is-null-without-an-answer" {
    $server = Start-FakeHttpServer -Routes @{}
    Assert-Equal $null (Get-VoicevoxVersion -BaseUrl $server.Url)
    Assert-Equal $null (Get-VoicevoxVersion -BaseUrl "http://127.0.0.1:$(Get-FreeTcpPort)")
}

Complete-TestFile -ResultPath $ResultPath
