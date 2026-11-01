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
