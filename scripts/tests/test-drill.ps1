# drill-redis-restart.ps1 と判定の部品（lib/drill.ps1）のテスト。
# 実の Redis は再起動しない。段取りは偽の処理と偽の時計で、Redis のクライアントは偽の RESP サーバで、
# 入口のスクリプトは偽の docker と偽の C2 / V2 で確かめる。実サービスにも正史にも触らない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("health", "drill")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$script:Drill = Join-Path $script:ScriptsDir "drill-redis-restart.ps1"
$script:DevStream = "aibyss:events-dev"

# ─── 偽の Redis（RESP） ─────────────────────────────────────────

function Start-FakeRedisServer {
    <#
    .SYNOPSIS
        loopback の高位ポートで、決まった応答を返す偽の Redis を立てる。

    .DESCRIPTION
        1 接続に 1 コマンドを受け、コマンド名ごとの応答（RESP の生の文字列）を返して閉じる。
        受けたコマンドは引数の配列として Received に積む（XADD の JSON がそのまま届いたかを確かめるため）。

    .PARAMETER Replies
        コマンド名（大文字）ごとの応答。@{ PING = "+PONG`r`n" } の形。ないものには -ERR を返す。

    .OUTPUTS
        PSCustomObject（Port, Received）
    #>
    param([Parameter(Mandatory)][hashtable]$Replies)

    $port = Get-FreeTcpPort
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port)
    $listener.Start()
    $received = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()

    $runner = [powershell]::Create()
    [void]$runner.AddScript({
        param($Listener, $Replies, $Received)
        function Read-Line($Stream) {
            $bytes = [System.Collections.Generic.List[byte]]::new()
            while ($true) {
                $value = $Stream.ReadByte()
                if ($value -lt 0) { throw "closed" }
                if ($value -eq 10 -and $bytes.Count -gt 0 -and $bytes[$bytes.Count - 1] -eq 13) {
                    $bytes.RemoveAt($bytes.Count - 1)
                    return [System.Text.Encoding]::UTF8.GetString($bytes.ToArray())
                }
                $bytes.Add([byte]$value)
            }
        }
        while ($true) {
            try {
                $client = $Listener.AcceptTcpClient()
            } catch {
                break
            }
            try {
                $stream = $client.GetStream()
                $stream.ReadTimeout = 5000
                $count = [int](Read-Line $stream).Substring(1)
                $arguments = [System.Collections.Generic.List[string]]::new()
                for ($i = 0; $i -lt $count; $i++) {
                    $length = [int](Read-Line $stream).Substring(1)
                    $buffer = [byte[]]::new($length + 2)
                    $read = 0
                    while ($read -lt $buffer.Length) {
                        $chunk = $stream.Read($buffer, $read, $buffer.Length - $read)
                        if ($chunk -le 0) { throw "closed" }
                        $read += $chunk
                    }
                    $arguments.Add([System.Text.Encoding]::UTF8.GetString($buffer, 0, $length))
                }
                $Received.Enqueue($arguments.ToArray())
                $reply = $Replies[$arguments[0].ToUpperInvariant()]
                if (-not $reply) { $reply = "-ERR unknown command`r`n" }
                $bytes = [System.Text.Encoding]::UTF8.GetBytes($reply)
                $stream.Write($bytes, 0, $bytes.Length)
            } catch {
                $null = $_
            } finally {
                $client.Dispose()
            }
        }
    }).AddArgument($listener).AddArgument($Replies).AddArgument($received)
    $handle = $runner.BeginInvoke()

    $server = [pscustomobject]@{ Port = $port; Url = ""; Listener = $listener; Runner = $runner; Handle = $handle; Received = $received }
    $script:FakeServers.Add($server)
    return $server
}

function Get-ReceivedCommands {
    <#
    .SYNOPSIS
        偽の Redis が受けたコマンドの名前を、受けた順に返す。

    .PARAMETER Server
        Start-FakeRedisServer の結果。

    .OUTPUTS
        string の配列
    #>
    param([Parameter(Mandatory)]$Server)
    return @($Server.Received.ToArray() | ForEach-Object { $_[0].ToUpperInvariant() })
}

function Assert-ThrowsMatch {
    <#
    .SYNOPSIS
        処理が例外を投げ、その文面が正規表現に一致することを確かめる。

    .DESCRIPTION
        WHY: ハーネスの Assert-Throws は例外の有無だけを見る。別の理由（引数の誤りなど）で落ちても通ってしまうので、
        拒否や接続の失敗の理由まで確かめる。

    .PARAMETER Body
        確かめる処理。

    .PARAMETER Pattern
        例外の文面に一致するはずの正規表現。

    .PARAMETER Message
        失敗時の説明。
    #>
    param([scriptblock]$Body, [string]$Pattern, [string]$Message = "")
    $text = $null
    try {
        $null = & $Body
    } catch {
        $text = $_.Exception.Message
    }
    if ($null -eq $text) {
        throw "Assert-ThrowsMatch: 例外になりません $Message"
    }
    if ($text -notmatch $Pattern) {
        throw "Assert-ThrowsMatch: [$text] が [$Pattern] に一致しません $Message"
    }
}

$script:PendingZero = "*4`r`n:0`r`n`$-1`r`n`$-1`r`n*-1`r`n"
$script:InfoServerBody = "# Server`r`nredis_version:7.4.12`r`nrun_id:0123456789abcdef0123456789abcdef01234567`r`n"
$script:HealthyRedisReplies = @{
    PING     = "+PONG`r`n"
    INFO     = "`$$([System.Text.Encoding]::UTF8.GetByteCount($script:InfoServerBody))`r`n$($script:InfoServerBody)`r`n"
    XPENDING = $script:PendingZero
    XADD     = "`$15`r`n1763200000000-0`r`n"
}

# ─── 段取りの偽物（偽の時計で、実時間を待たない） ─────────────────

function Reset-DrillFake {
    <#
    .SYNOPSIS
        段取りのテスト用の偽の状態を作り直す。

    .PARAMETER RestartPolls
        再起動が終わるまでに「まだ」と答える回数。

    .OUTPUTS
        なし（$script:Fake を作り直す）
    #>
    param([int]$RestartPolls = 2)

    $script:Fake = @{
        Now                 = [datetime]::new(2026, 11, 15, 0, 0, 0, [System.DateTimeKind]::Utc)
        Published           = [System.Collections.Generic.List[object]]::new()
        Attempts            = 0
        Restarting          = $false
        RestartStarted      = $false
        RestartPollsLeft    = $RestartPolls
        RestartResult       = [pscustomobject]@{ Ok = $true; Reason = "" }
        FailWhileRestarting = $true
        FailAlways          = $false
        FailAfterRestart    = $false
        DropEventIds        = @()
        SkipCaptions        = $false
        DoubleCaptions      = $false
        IncompleteReads     = 0
        TimelineReads       = 0
        Pending             = @{ "cg-c2-dev" = 0; "cg-v2" = 0 }
        Pids                = @(4242)
        PidCalls            = 0
        RunIds              = @("aaaa1111", "bbbb2222")
        RunIdCalls          = 0
    }
}

$script:FakeOps = @{
    Publish      = {
        param($DrillEvent)
        $script:Fake.Attempts++
        if ($script:Fake.FailAlways -or ($script:Fake.Restarting -and $script:Fake.FailWhileRestarting) -or ($script:Fake.RestartStarted -and -not $script:Fake.Restarting -and $script:Fake.FailAfterRestart)) {
            throw "Redis (127.0.0.1:1) へ接続できません"
        }
        $script:Fake.Published.Add($DrillEvent)
        return $true
    }
    StartRestart = {
        $script:Fake.RestartStarted = $true
        $script:Fake.Restarting = $true
        return "fake-job"
    }
    PollRestart  = {
        param($Handle)
        if ($script:Fake.RestartPollsLeft -gt 0) {
            $script:Fake.RestartPollsLeft--
            return $null
        }
        $script:Fake.Restarting = $false
        return $script:Fake.RestartResult
    }
    ReadTimeline = {
        $script:Fake.TimelineReads++
        $events = [System.Collections.Generic.List[object]]::new()
        $published = @($script:Fake.Published)
        if ($script:Fake.TimelineReads -le $script:Fake.IncompleteReads) {
            # C2 がまだ追いついていない（最後の 1 組がない）
            $published = @($published | Select-Object -First ([Math]::Max(0, $published.Count - 3)))
        }
        foreach ($drillEvent in $published) {
            if ($drillEvent["event_id"] -in $script:Fake.DropEventIds) {
                continue
            }
            $events.Add([pscustomobject]@{ event_id = $drillEvent["event_id"]; type = $drillEvent["type"]; stream_idx = $events.Count; links = @($drillEvent["links"]) })
            if ($drillEvent["type"] -eq "tts.done" -and -not $script:Fake.SkipCaptions) {
                $copies = if ($script:Fake.DoubleCaptions) { 2 } else { 1 }
                for ($i = 0; $i -lt $copies; $i++) {
                    $events.Add([pscustomobject]@{ event_id = [guid]::NewGuid().ToString(); type = "hud.caption"; stream_idx = $events.Count; links = @($drillEvent["event_id"]) })
                }
            }
        }
        return , $events.ToArray()
    }
    ReadPending  = { param($Group) return $script:Fake.Pending[$Group] }
    GetV2Pid     = {
        $index = [Math]::Min($script:Fake.PidCalls, $script:Fake.Pids.Count - 1)
        $script:Fake.PidCalls++
        return $script:Fake.Pids[$index]
    }
    ReadRunId    = {
        $index = [Math]::Min($script:Fake.RunIdCalls, $script:Fake.RunIds.Count - 1)
        $script:Fake.RunIdCalls++
        return $script:Fake.RunIds[$index]
    }
    Sleep        = { param($Milliseconds) $script:Fake.Now = $script:Fake.Now.AddMilliseconds($Milliseconds) }
    Now          = { $script:Fake.Now }
}

function Invoke-FakeDrill {
    <#
    .SYNOPSIS
        偽の処理で Invoke-RedisRestartDrill を流す。表示は捨てる。

    .OUTPUTS
        Invoke-RedisRestartDrill の結果
    #>
    return Invoke-RedisRestartDrill -StreamId "drill-test" @script:FakeOps `
        -TripletsBefore 2 -TripletsAfter 2 -IntervalMs 250 `
        -RestartTimeoutSec 60 -AfterTimeoutSec 30 -VerifyTimeoutSec 20 -PollMs 1000 6>$null
}

function New-TimelineEvent {
    <#
    .SYNOPSIS
        C2 の timeline の 1 件（Invoke-RestMethod が返す形）を作る。

    .OUTPUTS
        PSCustomObject
    #>
    param([string]$Type, [int]$Index, [string]$EventId, [string[]]$Links = @())
    return [pscustomobject]@{ event_id = $EventId; type = $Type; stream_idx = $Index; links = $Links }
}

function New-PublishedTriplet {
    <#
    .SYNOPSIS
        XADD に成功した 1 組と、それを正しく保存した timeline を返す。

    .OUTPUTS
        PSCustomObject（Published, Timeline）
    #>
    $triplet = @(New-DrillTriplet -StreamId "drill-test" -Index 0)
    $timeline = @(
        (New-TimelineEvent "utterance.final" 0 $triplet[0]["event_id"]),
        (New-TimelineEvent "llm.final" 1 $triplet[1]["event_id"] @($triplet[0]["event_id"])),
        (New-TimelineEvent "tts.done" 2 $triplet[2]["event_id"] @($triplet[1]["event_id"])),
        (New-TimelineEvent "hud.caption" 3 "caption-1" @($triplet[2]["event_id"]))
    )
    return [pscustomobject]@{ Published = $triplet; Timeline = $timeline }
}

# ─── 向き先の拒否 ─────────────────────────────────────────────

Invoke-TestCase "refusal-dev-target-is-allowed" {
    Assert-Equal $null (Get-DrillRefusal -StreamKey $script:DevStream -C2Url "http://127.0.0.1:8101" -RedisHost "127.0.0.1")
}

Invoke-TestCase "refusal-prod-stream-is-refused" {
    Assert-Match (Get-DrillRefusal -StreamKey "aibyss:events" -C2Url "http://127.0.0.1:8101" -RedisHost "127.0.0.1") "本番のストリーム"
}

Invoke-TestCase "refusal-prod-c2-is-refused" {
    Assert-Match (Get-DrillRefusal -StreamKey $script:DevStream -C2Url "http://127.0.0.1:8100" -RedisHost "127.0.0.1") "本番の C2"
}

Invoke-TestCase "refusal-empty-stream-is-refused" {
    Assert-Match (Get-DrillRefusal -StreamKey "  " -C2Url "http://127.0.0.1:8101" -RedisHost "127.0.0.1") "空"
}

Invoke-TestCase "refusal-redis-off-loopback-is-refused" {
    foreach ($address in @("192.0.2.10", "localhost", "redis.example")) {
        Assert-Match (Get-DrillRefusal -StreamKey $script:DevStream -C2Url "http://127.0.0.1:8101" -RedisHost $address) "loopback" $address
    }
    Assert-Equal $null (Get-DrillRefusal -StreamKey $script:DevStream -C2Url "http://127.0.0.1:8101" -RedisHost "::1")
}

# ─── 試験の event ─────────────────────────────────────────────

Invoke-TestCase "event-has-the-required-envelope-fields" {
    $event = New-DrillEvent -Type "tts.done" -StreamId "drill-x" -TraceId "t" -Seq 2 -Text "drill 1 answer" -Links @("00000000-0000-4000-8000-000000000000")
    foreach ($name in @("ver", "event_id", "ts", "stream_id", "session_id", "trace_id", "type", "source", "payload")) {
        Assert-True ($event.Contains($name)) $name
    }
    Assert-Equal "0.1" $event["ver"]
    Assert-Match $event["event_id"] '^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
    Assert-Match $event["ts"] '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z$'
    Assert-Equal "drill" $event["source"]
    Assert-Equal 1000 $event["payload"]["duration_ms"]
    # スキーマは additionalProperties: false。stream_idx は C2 の専権なので持たせない（G-1）
    Assert-False ($event.Contains("stream_idx"))
    $json = $event | ConvertTo-Json -Depth 5 -Compress
    Assert-Match $json '"links":\["00000000-0000-4000-8000-000000000000"\]'
}

Invoke-TestCase "event-ts-is-now-so-v2-does-not-skip-it" {
    $event = New-DrillEvent -Type "utterance.final" -StreamId "drill-x" -TraceId "t" -Seq 0 -Text "x"
    $ts = [datetime]::Parse($event["ts"], [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AdjustToUniversal)
    Assert-True ([Math]::Abs(([datetime]::UtcNow - $ts).TotalSeconds) -lt 5) $event["ts"]
}

Invoke-TestCase "triplet-links-the-chain-like-l2" {
    $triplet = @(New-DrillTriplet -StreamId "drill-x" -Index 4)
    Assert-Equal 3 $triplet.Count
    Assert-Equal "utterance.final,llm.final,tts.done" (($triplet | ForEach-Object { $_["type"] }) -join ",")
    Assert-False ($triplet[0].Contains("links"))
    Assert-Equal $triplet[0]["event_id"] @($triplet[1]["links"])[0]
    Assert-Equal $triplet[1]["event_id"] @($triplet[2]["links"])[0]
    Assert-Equal 1 @($triplet | ForEach-Object { $_["trace_id"] } | Select-Object -Unique).Count
    Assert-Match $triplet[0]["payload"]["text"] "^drill 5 "
}

# ─── RESP の組み立てと読み取り ─────────────────────────────────

Invoke-TestCase "resp-encodes-lengths-in-bytes" {
    $bytes = ConvertTo-RespCommand -Arguments @("XADD", "s", "*", "event", '{"text":"深海"}')
    Assert-True ($bytes -is [byte[]]) "byte[] で返す"
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    # 「深海」は UTF-8 で 6 バイトなので、JSON は 13 文字だが 17 バイト
    Assert-Equal "*5`r`n`$4`r`nXADD`r`n`$1`r`ns`r`n`$1`r`n*`r`n`$5`r`nevent`r`n`$17`r`n{`"text`":`"深海`"}`r`n" $text
}

Invoke-TestCase "resp-reads-every-reply-kind" {
    $raw = "+OK`r`n-ERR boom`r`n:42`r`n`$3`r`nfoo`r`n`$-1`r`n*2`r`n:1`r`n*1`r`n`$2`r`nab`r`n*-1`r`n`$6`r`n深海`r`n"
    $stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($raw))
    $simple = Read-RespReply -Stream $stream
    Assert-Equal "string|OK" "$($simple.Kind)|$($simple.Value)"
    $errorReply = Read-RespReply -Stream $stream
    Assert-Equal "error|ERR boom" "$($errorReply.Kind)|$($errorReply.Value)"
    $integer = Read-RespReply -Stream $stream
    Assert-Equal "integer|42" "$($integer.Kind)|$($integer.Value)"
    $bulk = Read-RespReply -Stream $stream
    Assert-Equal "string|foo" "$($bulk.Kind)|$($bulk.Value)"
    Assert-Equal "nil" (Read-RespReply -Stream $stream).Kind
    $array = Read-RespReply -Stream $stream
    Assert-Equal "array" $array.Kind
    Assert-Equal 2 @($array.Value).Count
    Assert-Equal "ab" @(@($array.Value)[1].Value)[0].Value
    Assert-Equal "nil" (Read-RespReply -Stream $stream).Kind
    Assert-Equal "深海" (Read-RespReply -Stream $stream).Value
}

Invoke-TestCase "resp-cut-off-reply-is-an-error" {
    $stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes("`$10`r`nabc"))
    Assert-ThrowsMatch { Read-RespReply -Stream $stream } "接続を閉じました"
}

Invoke-TestCase "pending-count-reads-only-the-number" {
    $stream = [System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes("*4`r`n:3`r`n`$3`r`n1-0`r`n`$3`r`n3-0`r`n*1`r`n*2`r`n`$5`r`nhost1`r`n`$1`r`n3`r`n"))
    Assert-Equal 3 (Get-DrillPendingCount -Reply (Read-RespReply -Stream $stream))
    $empty = Read-RespReply -Stream ([System.IO.MemoryStream]::new([System.Text.Encoding]::UTF8.GetBytes($script:PendingZero)))
    Assert-Equal 0 (Get-DrillPendingCount -Reply $empty)
    $noGroup = [pscustomobject]@{ Kind = "error"; Value = "NOGROUP No such key" }
    Assert-Equal $null (Get-DrillPendingCount -Reply $noGroup)
}

# ─── 送ってよいコマンド ─────────────────────────────────────────

Invoke-TestCase "allowlist-allows-ping-info-xadd-and-pending-summary" {
    Assert-DrillRedisCommandAllowed -Arguments @("PING") -StreamKey $script:DevStream
    Assert-DrillRedisCommandAllowed -Arguments @("INFO", "server") -StreamKey $script:DevStream
    Assert-DrillRedisCommandAllowed -Arguments @("XADD", $script:DevStream, "*", "event", "{}") -StreamKey $script:DevStream
    Assert-DrillRedisCommandAllowed -Arguments @("XPENDING", $script:DevStream, "cg-v2") -StreamKey $script:DevStream
}

Invoke-TestCase "allowlist-allows-only-the-server-section-of-info" {
    # 他の節には clients（接続元の一覧）や keyspace などが入る。run_id だけを読むので server だけにする。
    foreach ($command in @(@("INFO"), @("INFO", "all"), @("INFO", "clients"), @("INFO", "server", "clients"))) {
        Assert-ThrowsMatch { Assert-DrillRedisCommandAllowed -Arguments $command -StreamKey $script:DevStream } "送れません" ($command -join " ")
    }
}

Invoke-TestCase "run-id-is-read-from-info-server" {
    $reply = [pscustomobject]@{ Kind = "string"; Value = $script:InfoServerBody }
    Assert-Equal "0123456789abcdef0123456789abcdef01234567" (Get-DrillRunId -Reply $reply)
    Assert-Equal $null (Get-DrillRunId -Reply ([pscustomobject]@{ Kind = "string"; Value = "# Server`r`nredis_version:7.4.12`r`n" }))
    Assert-Equal $null (Get-DrillRunId -Reply ([pscustomobject]@{ Kind = "error"; Value = "ERR unknown" }))
}

Invoke-TestCase "liveness-says-how-to-bring-redis-back-only-when-it-is-down" {
    $quiet = @(& { Write-DrillRedisLiveness -Ping { $true } } 6>&1)
    Assert-Equal $true ($quiet | Where-Object { $_ -is [bool] } | Select-Object -First 1)
    Assert-Equal 0 @($quiet | Where-Object { $_ -isnot [bool] }).Count "応答するなら何も表示しない"
    foreach ($ping in @({ $false }, { throw "connection refused" })) {
        $output = @(& { Write-DrillRedisLiveness -Ping $ping } 6>&1)
        Assert-Equal $false ($output | Where-Object { $_ -is [bool] } | Select-Object -First 1)
        Assert-Match (($output | Where-Object { $_ -isnot [bool] }) -join " ") "docker compose up -d redis"
    }
}

Invoke-TestCase "allowlist-refuses-everything-else" {
    $refused = @(
        @("XRANGE", $script:DevStream, "-", "+"),
        @("XREAD", "STREAMS", $script:DevStream, "0"),
        @("XADD", "aibyss:events", "*", "event", "{}"),
        @("XADD", "aibyss:events-other", "*", "event", "{}"),
        @("XADD", $script:DevStream, "MAXLEN", "1", "*"),
        @("XPENDING", $script:DevStream, "cg-v2", "-", "+", "10"),
        @("XPENDING", "aibyss:events", "cg-v2"),
        @("XGROUP", "DESTROY", $script:DevStream, "cg-v2"),
        @("DEL", $script:DevStream),
        @("FLUSHALL")
    )
    foreach ($command in $refused) {
        Assert-ThrowsMatch { Assert-DrillRedisCommandAllowed -Arguments $command -StreamKey $script:DevStream } "送れません" ($command -join " ")
    }
}

Invoke-TestCase "allowlist-refuses-the-prod-stream-as-the-target" {
    Assert-ThrowsMatch { Assert-DrillRedisCommandAllowed -Arguments @("PING") -StreamKey "aibyss:events" } "本番"
    Assert-ThrowsMatch { Assert-DrillRedisCommandAllowed -Arguments @("PING") -StreamKey "" } "空"
}

Invoke-TestCase "allowlist-error-does-not-echo-the-json" {
    try {
        Assert-DrillRedisCommandAllowed -Arguments @("XADD", "other", "*", "event", '{"text":"secret-utterance"}') -StreamKey $script:DevStream
        throw "例外になりません"
    } catch {
        Assert-NotMatch $_.Exception.Message "secret-utterance"
    }
}

# ─── Redis のクライアント（偽の RESP サーバ） ─────────────────────

Invoke-TestCase "client-sends-xadd-intact-and-reads-the-id" {
    $redis = Start-FakeRedisServer -Replies $script:HealthyRedisReplies
    $json = '{"text":"深海 \"quoted\""}'
    $reply = Invoke-DrillRedisCommand -Arguments @("XADD", $script:DevStream, "*", "event", $json) -StreamKey $script:DevStream -Port $redis.Port
    Assert-Equal "string|1763200000000-0" "$($reply.Kind)|$($reply.Value)"
    $sent = @($redis.Received.ToArray())[0]
    Assert-Equal $json $sent[4]
    Assert-Equal $script:DevStream $sent[1]
}

Invoke-TestCase "client-returns-error-replies-as-errors" {
    $redis = Start-FakeRedisServer -Replies @{ XADD = "-LOADING Redis is loading the dataset in memory`r`n" }
    $reply = Invoke-DrillRedisCommand -Arguments @("XADD", $script:DevStream, "*", "event", "{}") -StreamKey $script:DevStream -Port $redis.Port
    Assert-Equal "error" $reply.Kind
    Assert-Match $reply.Value "^LOADING"
}

Invoke-TestCase "client-closed-port-fails-within-the-limit" {
    $port = New-ReservedTcpPort
    $started = Get-Date
    Assert-ThrowsMatch { Invoke-DrillRedisCommand -Arguments @("PING") -StreamKey $script:DevStream -Port $port -TimeoutMs 500 } "接続できません"
    Assert-True (((Get-Date) - $started).TotalSeconds -lt 3) "上限 (500 ms) で諦める"
}

Invoke-TestCase "client-checks-the-allowlist-before-connecting" {
    $redis = Start-FakeRedisServer -Replies $script:HealthyRedisReplies
    Assert-ThrowsMatch { Invoke-DrillRedisCommand -Arguments @("XRANGE", $script:DevStream, "-", "+") -StreamKey $script:DevStream -Port $redis.Port } "送れません"
    Start-Sleep -Milliseconds 200
    Assert-Equal 0 @(Get-ReceivedCommands -Server $redis).Count
}

# ─── timeline の判定 ───────────────────────────────────────────

Invoke-TestCase "timeline-complete-passes" {
    $case = New-PublishedTriplet
    $judged = Test-DrillTimeline -Events $case.Timeline -Published $case.Published
    Assert-Equal 0 @($judged.Problems).Count (@($judged.Problems) -join " / ")
    Assert-Equal 0 @($judged.Notes).Count
}

Invoke-TestCase "timeline-missing-event-fails" {
    $case = New-PublishedTriplet
    $timeline = @($case.Timeline | Where-Object { $_.type -ne "llm.final" } | ForEach-Object -Begin { $i = 0 } -Process { $_.stream_idx = $i; $i++; $_ })
    $judged = Test-DrillTimeline -Events $timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "3 件のうち 1 件が C2 にありません \(llm.final 1\)"
}

Invoke-TestCase "timeline-tts-without-caption-fails" {
    $case = New-PublishedTriplet
    $timeline = @($case.Timeline | Where-Object { $_.type -ne "hud.caption" })
    $judged = Test-DrillTimeline -Events $timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "hud.caption のない tts.done が 1 件"
}

Invoke-TestCase "timeline-caption-for-another-event-does-not-count" {
    $case = New-PublishedTriplet
    $case.Timeline[3].links = @("someone-else")
    $judged = Test-DrillTimeline -Events $case.Timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "hud.caption のない tts.done"
}

Invoke-TestCase "timeline-double-caption-is-only-a-note" {
    $case = New-PublishedTriplet
    $timeline = @($case.Timeline) + @(New-TimelineEvent "hud.caption" 4 "caption-2" @($case.Published[2]["event_id"]))
    $judged = Test-DrillTimeline -Events $timeline -Published $case.Published
    Assert-Equal 0 @($judged.Problems).Count (@($judged.Problems) -join " / ")
    Assert-Match (@($judged.Notes) -join " / ") "字幕が 2 件以上ある tts.done が 1 件"
}

Invoke-TestCase "timeline-order-different-from-xadd-fails" {
    $case = New-PublishedTriplet
    $case.Timeline[0].stream_idx = 1
    $case.Timeline[1].stream_idx = 0
    $judged = Test-DrillTimeline -Events $case.Timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "XADD の順と違います"
}

Invoke-TestCase "timeline-gap-in-stream-idx-fails" {
    $case = New-PublishedTriplet
    $case.Timeline[3].stream_idx = 5
    $judged = Test-DrillTimeline -Events $case.Timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "0 からの連番ではありません"
}

Invoke-TestCase "timeline-same-event-twice-fails" {
    $case = New-PublishedTriplet
    $timeline = @($case.Timeline) + @(New-TimelineEvent "utterance.final" 4 $case.Published[0]["event_id"])
    $judged = Test-DrillTimeline -Events $timeline -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "同じ event_id が 2 回以上"
}

Invoke-TestCase "timeline-extra-event-from-an-unclear-xadd-is-allowed" {
    # 応答の前に接続が切れた XADD は、失敗と数えたが Redis には入っている。取りこぼしではない。
    $case = New-PublishedTriplet
    $timeline = @($case.Timeline) + @(New-TimelineEvent "utterance.final" 4 "11111111-1111-4111-8111-111111111111")
    $judged = Test-DrillTimeline -Events $timeline -Published $case.Published
    Assert-Equal 0 @($judged.Problems).Count (@($judged.Problems) -join " / ")
}

Invoke-TestCase "timeline-empty-with-published-events-fails" {
    $case = New-PublishedTriplet
    $judged = Test-DrillTimeline -Events @() -Published $case.Published
    Assert-Match (@($judged.Problems) -join " / ") "3 件のうち 3 件が C2 にありません"
}

# ─── 段取り（偽の処理と偽の時計） ────────────────────────────────

Invoke-TestCase "drill-passes-when-c2-and-v2-catch-up" {
    Reset-DrillFake -RestartPolls 2
    $result = Invoke-FakeDrill
    Assert-Equal 0 $result.ExitCode (@($result.Problems) -join " / ")
    Assert-True $script:Fake.RestartStarted "再起動した"
    # 前の 2 組と後の 2 組は通り、再起動の最中の 2 組（6 件）は失敗として数えるだけ
    Assert-Equal 12 $result.Published
    Assert-Equal 6 $result.FailedPublishes
    Assert-Equal 4242 $result.PidBefore
    Assert-Equal 4242 $result.PidAfter
}

Invoke-TestCase "drill-fails-when-c2-loses-an-event" {
    Reset-DrillFake
    # 再起動の後の 1 件（10 件目）を、C2 が取りこぼしたことにする
    $originalPublish = $script:FakeOps.Publish
    try {
        $script:FakeOps.Publish = {
            param($DrillEvent)
            $ok = & $originalPublish $DrillEvent
            if ($ok -and $script:Fake.Published.Count -eq 10) {
                $script:Fake.DropEventIds = @($DrillEvent["event_id"])
            }
            return $ok
        }
        $result = Invoke-FakeDrill
    } finally {
        $script:FakeOps.Publish = $originalPublish
    }
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "のうち 1 件が C2 にありません"
}

Invoke-TestCase "drill-fails-when-v2-makes-no-caption" {
    Reset-DrillFake
    $script:Fake.SkipCaptions = $true
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "hud.caption のない tts.done が 4 件"
}

Invoke-TestCase "drill-double-captions-pass-with-a-note" {
    Reset-DrillFake
    $script:Fake.DoubleCaptions = $true
    $result = Invoke-FakeDrill
    Assert-Equal 0 $result.ExitCode (@($result.Problems) -join " / ")
    Assert-Match (@($result.Notes) -join " / ") "字幕が 2 件以上"
}

Invoke-TestCase "drill-waits-for-c2-to-catch-up" {
    Reset-DrillFake
    $script:Fake.IncompleteReads = 3
    $result = Invoke-FakeDrill
    Assert-Equal 0 $result.ExitCode (@($result.Problems) -join " / ")
    Assert-Equal 4 $script:Fake.TimelineReads
}

Invoke-TestCase "drill-fails-when-pending-remains" {
    Reset-DrillFake
    $script:Fake.Pending["cg-v2"] = 2
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "cg-v2 の XPENDING が 2 件残っています"
}

Invoke-TestCase "drill-fails-when-pending-cannot-be-read" {
    Reset-DrillFake
    $script:Fake.Pending["cg-c2-dev"] = $null
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "cg-c2-dev の XPENDING を読めません"
}

Invoke-TestCase "drill-fails-when-v2-was-restarted" {
    Reset-DrillFake
    $script:Fake.Pids = @(4242, 5151)
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "V2 の PID が変わりました \(4242 → 5151\)"
}

Invoke-TestCase "drill-fails-when-v2-is-gone-after" {
    Reset-DrillFake
    $script:Fake.Pids = @(4242, $null)
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "V2 の PID が見つかりません"
}

Invoke-TestCase "drill-does-not-start-without-the-v2-pid" {
    Reset-DrillFake
    $script:Fake.Pids = @($null)
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Equal 0 $script:Fake.Attempts "何も流さない"
    Assert-False $script:Fake.RestartStarted
}

Invoke-TestCase "drill-does-not-restart-when-redis-is-down-before" {
    Reset-DrillFake
    $script:Fake.FailAlways = $true
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "再起動の前に XADD できません"
    Assert-False $script:Fake.RestartStarted "再起動しない"
}

Invoke-TestCase "drill-fails-when-the-restart-fails" {
    Reset-DrillFake
    $script:Fake.RestartResult = [pscustomobject]@{ Ok = $false; Reason = "docker compose restart redis が失敗しました (exit 1)" }
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "docker compose up -d redis"
}

Invoke-TestCase "drill-fails-when-the-restart-hangs" {
    Reset-DrillFake -RestartPolls 100000
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "再起動が 60 秒で終わりません"
}

Invoke-TestCase "drill-fails-when-xadd-never-comes-back" {
    Reset-DrillFake
    $script:Fake.FailAfterRestart = $true
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "再起動の後 30 秒たっても XADD が通りません"
}

Invoke-TestCase "drill-fails-when-the-redis-it-writes-to-was-not-restarted" {
    # XADD の向き先が compose の redis でない（別のポートの Redis など）と、再起動しても consumer は何も経験しない。
    # 再起動の最中の失敗が 0 件で、ほかの判定が全部通っても PASS にしない（査読で見つかった偽の PASS）。
    Reset-DrillFake
    $script:Fake.RunIds = @("same0001", "same0001")
    $script:Fake.FailWhileRestarting = $false
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Equal 0 $result.FailedPublishes
    Assert-Match (@($result.Problems) -join " / ") "再起動されていません \(run_id が同じ\)"
}

Invoke-TestCase "drill-passes-with-no-failed-xadd-when-the-run-id-changed" {
    # 再起動が一瞬で終わって XADD が 1 件も失敗しなくても、run_id が変われば consumer の接続は切れている。
    Reset-DrillFake
    $script:Fake.FailWhileRestarting = $false
    $result = Invoke-FakeDrill
    Assert-Equal 0 $result.ExitCode (@($result.Problems) -join " / ")
    Assert-Equal 0 $result.FailedPublishes
}

Invoke-TestCase "drill-does-not-start-without-the-run-id" {
    Reset-DrillFake
    $script:Fake.RunIds = @($null)
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "run_id を読めません"
    Assert-Equal 0 $script:Fake.Attempts "何も流さない"
    Assert-False $script:Fake.RestartStarted
}

Invoke-TestCase "drill-fails-when-the-run-id-cannot-be-read-after" {
    Reset-DrillFake
    $script:Fake.RunIds = @("aaaa1111", $null)
    $result = Invoke-FakeDrill
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "再起動の後に Redis の run_id を読めません"
}

Invoke-TestCase "drill-fails-when-the-timeline-cannot-be-read" {
    Reset-DrillFake
    $originalRead = $script:FakeOps.ReadTimeline
    try {
        $script:FakeOps.ReadTimeline = { return $null }
        $result = Invoke-FakeDrill
    } finally {
        $script:FakeOps.ReadTimeline = $originalRead
    }
    Assert-Equal 1 $result.ExitCode
    Assert-Match (@($result.Problems) -join " / ") "/timeline を読めません"
}

# ─── 再起動のジョブ（偽の docker） ─────────────────────────────────

Invoke-TestCase "restart-job-restarts-only-the-real-redis-service" {
    $sandbox = New-TestSandbox
    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ docker = @(@{ match = "^compose restart redis$"; exit = 0 }) }
    $job = Start-RedisRestart -WorkingDirectory $sandbox -DockerCommand (Join-Path $script:FakeToolsDir "docker.cmd") -Environment @{ FAKE_TOOL_SCENARIO = $scenario.ScenarioPath }
    $result = $null
    $deadline = (Get-Date).AddSeconds(60)
    while ($null -eq $result -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $result = Get-RedisRestartResult -Job $job
    }
    Assert-True ($null -ne $result) "60 秒で終わる"
    Assert-True $result.Ok $result.Reason
    $calls = @(Read-FakeToolCalls -Scenario $scenario -Tool "docker")
    Assert-Equal 1 $calls.Count
    Assert-Equal "compose restart redis" $calls[0].joined
    Assert-Equal (Resolve-Path -LiteralPath $sandbox).Path $calls[0].cwd
}

Invoke-TestCase "restart-job-failure-is-reported" {
    $sandbox = New-TestSandbox
    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ docker = @(@{ match = "^compose restart redis$"; stderr = "no such service"; exit = 1 }) }
    $job = Start-RedisRestart -WorkingDirectory $sandbox -DockerCommand (Join-Path $script:FakeToolsDir "docker.cmd") -Environment @{ FAKE_TOOL_SCENARIO = $scenario.ScenarioPath }
    $result = $null
    $deadline = (Get-Date).AddSeconds(60)
    while ($null -eq $result -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 100
        $result = Get-RedisRestartResult -Job $job
    }
    Assert-True ($null -ne $result) "60 秒で終わる"
    Assert-False $result.Ok
    Assert-Match $result.Reason "exit 1"
}

# ─── 入口のスクリプト（子プロセス） ────────────────────────────────

function New-DrillFixture {
    <#
    .SYNOPSIS
        入口のスクリプトを流すための偽の C2 / V2 / Redis / docker を用意する。

    .PARAMETER C2Stream
        偽の C2 の /health が返す stream。

    .PARAMETER C2Status
        偽の C2 の /health の HTTP ステータス。

    .PARAMETER PendingReply
        偽の Redis の XPENDING の応答。

    .OUTPUTS
        PSCustomObject（Arguments, Environment, Redis, Scenario）
    #>
    param(
        [string]$C2Stream = "aibyss:events-dev",
        [int]$C2Status = 200,
        [string]$PendingReply = $script:PendingZero
    )

    $c2Body = if ($C2Status -eq 200) { "{`"status`":`"ok`",`"stream`":`"$C2Stream`"}" } else { "{`"status`":`"degraded`",`"stream`":`"$C2Stream`",`"reason`":`"consumer_stale`"}" }
    $c2 = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = $C2Status; Body = $c2Body } }
    $v2 = Start-FakeHttpServer -Routes @{ "/health" = @{ Status = 200; Body = '{"status":"ok","stream":"aibyss:events-dev","ws_clients":{"loopback":0,"lan":0}}' } }
    $replies = @{} + $script:HealthyRedisReplies
    $replies["XPENDING"] = $PendingReply
    $redis = Start-FakeRedisServer -Replies $replies
    $sandbox = New-TestSandbox
    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ docker = @(@{ match = "^info"; stdout = "29.0.0"; exit = 0 }) }
    # 本番の C2 の確認は、押さえた（接続を拒む）ポートへ向ける。実の 8100 には繋がない。
    $prodC2Port = New-ReservedTcpPort
    return [pscustomobject]@{
        Arguments   = @("-C2Url", $c2.Url, "-V2Url", $v2.Url, "-RedisPort", "$($redis.Port)", "-ProdC2Url", "http://127.0.0.1:$prodC2Port")
        Environment = (Get-FakeToolEnvironment -Scenario $scenario)
        Redis       = $redis
        Scenario    = $scenario
    }
}

Invoke-TestCase "script-refuses-while-the-prod-c2-is-running" {
    # Redis は本番と共用。本番の C2 が動いている（配信中かもしれない）ときは、何にも触れずに止める（査読で見つかった）。
    $fixture = New-DrillFixture
    $prodPort = Get-FreeTcpPort
    $null = Start-FakeTcpListener -Port $prodPort
    $arguments = @($fixture.Arguments | Select-Object -SkipLast 1) + @("http://127.0.0.1:$prodPort")
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments $arguments -Environment $fixture.Environment
    Assert-Equal 2 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut "本番の C2 .* が動いています"
    Assert-Equal 0 @(Get-ReceivedCommands -Server $fixture.Redis).Count "Redis へ何も送らない"
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "docker を呼ばない"
}

Invoke-TestCase "script-refuses-the-prod-stream-before-touching-anything" {
    $fixture = New-DrillFixture
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments (@("-StreamKey", "aibyss:events") + $fixture.Arguments) -Environment $fixture.Environment
    Assert-Equal 2 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut "本番のストリーム"
    Assert-Equal 0 @(Get-ReceivedCommands -Server $fixture.Redis).Count "Redis へ何も送らない"
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "docker を呼ばない"
}

Invoke-TestCase "script-stops-before-xadd-when-c2-is-not-ok" {
    $fixture = New-DrillFixture -C2Status 503
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments $fixture.Arguments -Environment $fixture.Environment
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut "C2 の /health が 200 ではありません"
    Assert-Equal 0 @(Get-ReceivedCommands -Server $fixture.Redis).Count
}

Invoke-TestCase "script-stops-when-c2-reads-another-stream" {
    $fixture = New-DrillFixture -C2Stream "aibyss:events"
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments $fixture.Arguments -Environment $fixture.Environment
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut "C2: .*aibyss:events"
    Assert-Equal 0 @(Get-ReceivedCommands -Server $fixture.Redis).Count
}

Invoke-TestCase "script-stops-when-pending-exists-before-the-drill" {
    $fixture = New-DrillFixture -PendingReply "*4`r`n:3`r`n`$3`r`n1-0`r`n`$3`r`n3-0`r`n*-1`r`n"
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments $fixture.Arguments -Environment $fixture.Environment
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut "ドリルの前から cg-c2-dev の XPENDING が 3 件"
    Assert-True ("XADD" -notin @(Get-ReceivedCommands -Server $fixture.Redis)) "XADD しない"
}

Invoke-TestCase "script-dry-run-checks-everything-and-sends-no-xadd" {
    $fixture = New-DrillFixture
    $result = Invoke-ChildScript -ScriptPath $script:Drill -Arguments (@("-DryRun") + $fixture.Arguments) -Environment $fixture.Environment
    Assert-Equal 0 $result.ExitCode ($result.StdOut + $result.StdErr)
    Assert-Match $result.StdOut "-DryRun"
    Assert-Match $result.StdOut "V2 の PID: \d+"
    Assert-Equal "PING,INFO,XPENDING,XPENDING" ((Get-ReceivedCommands -Server $fixture.Redis) -join ",")
    $dockerCalls = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "docker" | ForEach-Object { $_.joined })
    Assert-True (@($dockerCalls | Where-Object { $_ -match "restart" }).Count -eq 0) "再起動しない: $($dockerCalls -join ' / ')"
}

Complete-TestFile -ResultPath $ResultPath
