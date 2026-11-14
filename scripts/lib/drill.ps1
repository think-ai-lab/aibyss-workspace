# ──────────────────────────────────────────────────────────────
# Redis の再起動のドリル（drill-redis-restart.ps1）の部品
# ──────────────────────────────────────────────────────────────
# dev のストリームへ試験の event を XADD し、途中で Redis を再起動して、C2 と V2 が自力で戻り、
# 取りこぼしなく追いつくかを確かめる。ここには判定と、Redis へ 1 コマンドだけ送る小さなクライアントを置く。
#
# WHY 自前の小さなクライアント: docker compose exec の redis-cli は 1 回ごとにプロセスを起動するので、
#      250 ms おきの XADD に間に合わない。JSON を引数で渡すと、引用の扱いもコマンドごとに変わる。
#      RESP（Redis の通信の形式）は長さ付きのバイト列なので、日本語や引用符を含む JSON もそのまま送れる。
# WHY コマンドの許可リスト: ストリームには実発話が入っている。ドリルが流せるのは、dev のストリームへの XADD と、
#      XPENDING の要約（件数だけを読む）と、INFO server（再起動を確かめる run_id だけを読む）と PING だけにする。
#      XRANGE や XREAD はここを通らない。

$script:DrillProdStreamKey = "aibyss:events"
$script:DrillProdC2Port = 8100

function Get-DrillRefusal {
    <#
    .SYNOPSIS
        ドリルの向き先を確かめ、流してはいけない理由を返す。

    .DESCRIPTION
        WHY: 試験の event が本番のストリームへ入ると、正史に残って取り消せない。スモークと違い、本番へ流す
        理由がないので、許可の切り替えは持たない。Redis は compose が loopback にだけ公開しているので、
        それ以外を指す設定は別の Redis への誤りとして止める。

    .PARAMETER StreamKey
        XADD するストリーム。

    .PARAMETER C2Url
        C2 のベース URL。

    .PARAMETER RedisHost
        Redis のアドレス。

    .OUTPUTS
        理由の文字列。問題なければ $null
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyString()][string]$StreamKey,
        [Parameter(Mandatory)][string]$C2Url,
        [Parameter(Mandatory)][string]$RedisHost
    )

    if (-not $StreamKey.Trim()) {
        return "ストリームが空です"
    }
    if ($StreamKey -eq $script:DrillProdStreamKey) {
        return "本番のストリーム ($StreamKey) ではドリルを流せません。試験の event が正史に残ります"
    }
    $c2Port = $null
    try {
        $c2Port = ([System.Uri]$C2Url).Port
    } catch {
        return "C2 の URL を読めません: $C2Url"
    }
    if ($c2Port -eq $script:DrillProdC2Port) {
        return "本番の C2 (port $c2Port) ではドリルを流せません"
    }
    $address = $null
    if (-not [System.Net.IPAddress]::TryParse($RedisHost, [ref]$address) -or -not [System.Net.IPAddress]::IsLoopback($address)) {
        return "Redis のアドレスは loopback の IP にしてください: $RedisHost"
    }
    return $null
}

function New-DrillEvent {
    <#
    .SYNOPSIS
        試験の event（Event Envelope v0.1）を 1 件作る。

    .DESCRIPTION
        C2 がスキーマで検証するので、必須の項目をすべて持たせる。ts は今の時刻にする。
        WHY: V2 は ts が V2_STALE_EVENT_SEC（既定 60 秒）より古い event から字幕を作らない。

    .PARAMETER Type
        event の type（utterance.final / llm.final / tts.done）。

    .PARAMETER StreamId
        stream_id。ドリルごとに新しくして、C2 の /timeline をこのドリルの分だけに絞る。

    .PARAMETER TraceId
        trace_id（1 組の 3 件で共通）。

    .PARAMETER Seq
        seq。

    .PARAMETER Text
        payload の text。

    .PARAMETER Links
        links（直前の event の event_id）。

    .OUTPUTS
        System.Collections.Specialized.OrderedDictionary
    #>
    param(
        [Parameter(Mandatory)][ValidateSet("utterance.final", "llm.final", "tts.done")][string]$Type,
        [Parameter(Mandatory)][string]$StreamId,
        [Parameter(Mandatory)][string]$TraceId,
        [Parameter(Mandatory)][int]$Seq,
        [Parameter(Mandatory)][string]$Text,
        [string[]]$Links = @()
    )

    $payload = [ordered]@{ text = $Text }
    switch ($Type) {
        "llm.final" { $payload["model"] = "drill" }
        "tts.done" { $payload["duration_ms"] = 1000; $payload["speaker"] = "drill" }
    }
    $event = [ordered]@{
        ver        = "0.1"
        event_id   = [guid]::NewGuid().ToString()
        ts         = [datetime]::UtcNow.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'", [System.Globalization.CultureInfo]::InvariantCulture)
        stream_id  = $StreamId
        session_id = $StreamId
        trace_id   = $TraceId
        type       = $Type
        source     = "drill"
        payload    = $payload
        seq        = $Seq
    }
    if ($Links.Count -gt 0) {
        $event["links"] = @($Links)
    }
    return $event
}

function New-DrillTriplet {
    <#
    .SYNOPSIS
        1 往復分の 3 件（utterance.final → llm.final → tts.done）を作る。

    .DESCRIPTION
        L2 と同じく、llm.final は utterance.final を、tts.done は llm.final を links に持つ。

    .PARAMETER StreamId
        stream_id。

    .PARAMETER Index
        何組目か（0 から）。本文と seq に使う。

    .OUTPUTS
        OrderedDictionary の配列（3 件）
    #>
    param(
        [Parameter(Mandatory)][string]$StreamId,
        [Parameter(Mandatory)][int]$Index
    )

    $traceId = [guid]::NewGuid().ToString()
    $label = "drill $($Index + 1)"
    $utterance = New-DrillEvent -Type "utterance.final" -StreamId $StreamId -TraceId $traceId -Seq 0 -Text "$label utterance"
    $llm = New-DrillEvent -Type "llm.final" -StreamId $StreamId -TraceId $traceId -Seq 1 -Text "$label answer" -Links @($utterance["event_id"])
    $tts = New-DrillEvent -Type "tts.done" -StreamId $StreamId -TraceId $traceId -Seq 2 -Text "$label answer" -Links @($llm["event_id"])
    return @($utterance, $llm, $tts)
}

function ConvertTo-RespCommand {
    <#
    .SYNOPSIS
        コマンドを RESP（Redis の通信の形式）のバイト列にする。

    .DESCRIPTION
        各引数を UTF-8 のバイト数付きで並べる。中身を解釈しないので、JSON の引用符や日本語もそのまま送れる。

    .PARAMETER Arguments
        コマンドと引数。

    .OUTPUTS
        byte[]
    #>
    param([Parameter(Mandatory)][string[]]$Arguments)

    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $buffer = [System.IO.MemoryStream]::new()
    try {
        $header = $utf8.GetBytes("*$($Arguments.Count)`r`n")
        $buffer.Write($header, 0, $header.Length)
        foreach ($argument in $Arguments) {
            $body = $utf8.GetBytes($argument)
            $prefix = $utf8.GetBytes("`$$($body.Length)`r`n")
            $buffer.Write($prefix, 0, $prefix.Length)
            $buffer.Write($body, 0, $body.Length)
            $buffer.Write([byte[]](13, 10), 0, 2)
        }
        # WHY: カンマを付けないと、PowerShell が配列を 1 バイトずつの出力へばらしてしまう。
        return , $buffer.ToArray()
    } finally {
        $buffer.Dispose()
    }
}

function Read-RespLine {
    <#
    .SYNOPSIS
        RESP の 1 行（CRLF まで）を読み、CRLF を除いて返す。

    .PARAMETER Stream
        読み取り元。

    .OUTPUTS
        string
    #>
    param([Parameter(Mandatory)][System.IO.Stream]$Stream)

    $bytes = [System.Collections.Generic.List[byte]]::new()
    while ($true) {
        $value = $Stream.ReadByte()
        if ($value -lt 0) {
            throw "Redis が応答の途中で接続を閉じました"
        }
        if ($value -eq 10 -and $bytes.Count -gt 0 -and $bytes[$bytes.Count - 1] -eq 13) {
            $bytes.RemoveAt($bytes.Count - 1)
            return [System.Text.Encoding]::UTF8.GetString($bytes.ToArray())
        }
        $bytes.Add([byte]$value)
    }
}

function Read-RespReply {
    <#
    .SYNOPSIS
        RESP の応答を 1 つ読む。

    .PARAMETER Stream
        読み取り元。

    .PARAMETER Depth
        配列の入れ子の深さ（内部用）。

    .OUTPUTS
        PSCustomObject（Kind, Value）。Kind は string / error / integer / nil / array。array の Value は応答の配列
    #>
    param(
        [Parameter(Mandatory)][System.IO.Stream]$Stream,
        [int]$Depth = 0
    )

    if ($Depth -gt 8) {
        throw "RESP の応答の入れ子が深すぎます"
    }
    $line = Read-RespLine -Stream $Stream
    if ($line.Length -eq 0) {
        throw "RESP の応答が空です"
    }
    $kind = $line.Substring(0, 1)
    $rest = $line.Substring(1)
    switch ($kind) {
        "+" { return [pscustomobject]@{ Kind = "string"; Value = $rest } }
        "-" { return [pscustomobject]@{ Kind = "error"; Value = $rest } }
        ":" { return [pscustomobject]@{ Kind = "integer"; Value = [long]$rest } }
        "$" {
            $length = [int]$rest
            if ($length -lt 0) {
                return [pscustomobject]@{ Kind = "nil"; Value = $null }
            }
            $buffer = [byte[]]::new($length + 2)
            $read = 0
            while ($read -lt $buffer.Length) {
                $count = $Stream.Read($buffer, $read, $buffer.Length - $read)
                if ($count -le 0) {
                    throw "Redis が応答の途中で接続を閉じました"
                }
                $read += $count
            }
            return [pscustomobject]@{ Kind = "string"; Value = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $length) }
        }
        "*" {
            $count = [int]$rest
            if ($count -lt 0) {
                return [pscustomobject]@{ Kind = "nil"; Value = $null }
            }
            $items = [System.Collections.Generic.List[object]]::new()
            for ($i = 0; $i -lt $count; $i++) {
                $items.Add((Read-RespReply -Stream $Stream -Depth ($Depth + 1)))
            }
            return [pscustomobject]@{ Kind = "array"; Value = $items.ToArray() }
        }
        default { throw "RESP の応答を読めません (先頭: $kind)" }
    }
}

function Assert-DrillRedisCommandAllowed {
    <#
    .SYNOPSIS
        ドリルが Redis へ送るコマンドが許可リストにあるかを確かめ、なければ例外にする。

    .DESCRIPTION
        許可するのは次の 4 つだけ。ストリームはドリルの向き先（本番と空は不可）に限る。
          PING
          INFO server（run_id だけを読む。Redis が本当に再起動したかの確認に使う）
          XADD <ストリーム> * event <JSON>
          XPENDING <ストリーム> <group>（要約。件数だけを読む）
        例外の文には引数を載せない（JSON の本文を出さないため）。

    .PARAMETER Arguments
        コマンドと引数。

    .PARAMETER StreamKey
        ドリルの向き先のストリーム。

    .OUTPUTS
        なし（許可されなければ例外）
    #>
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][AllowEmptyString()][string]$StreamKey
    )

    if (-not $StreamKey.Trim() -or $StreamKey -eq $script:DrillProdStreamKey) {
        throw "本番のストリームと空のストリームには送れません"
    }
    $name = $Arguments[0].ToUpperInvariant()
    $allowed = switch ($name) {
        "PING"     { $Arguments.Count -eq 1 }
        "INFO"     { $Arguments.Count -eq 2 -and $Arguments[1] -ieq "server" }
        "XADD"     { $Arguments.Count -eq 5 -and $Arguments[1] -ceq $StreamKey -and $Arguments[2] -eq "*" -and $Arguments[3] -ceq "event" }
        "XPENDING" { $Arguments.Count -eq 3 -and $Arguments[1] -ceq $StreamKey }
        default    { $false }
    }
    if (-not $allowed) {
        throw "ドリルではこのコマンドを送れません: $name ($($Arguments.Count) 個の引数)"
    }
}

function Invoke-DrillRedisCommand {
    <#
    .SYNOPSIS
        Redis へ許可されたコマンドを 1 つ送り、応答を返す。

    .DESCRIPTION
        1 回ごとに接続して閉じる。接続と応答の待ちには上限を置く。
        WHY: 再起動の最中は接続が拒まれるか、応答が返らない。上限がないと 250 ms おきの XADD が止まる。

    .PARAMETER Arguments
        コマンドと引数。

    .PARAMETER StreamKey
        ドリルの向き先のストリーム（許可リストの判定に使う）。

    .PARAMETER RedisHost
        Redis のアドレス。

    .PARAMETER Port
        Redis のポート。

    .PARAMETER TimeoutMs
        接続と応答をそれぞれ待つ上限。

    .OUTPUTS
        Read-RespReply の結果。接続できない、応答がない、形式が読めないときは例外
    #>
    param(
        [Parameter(Mandatory)][string[]]$Arguments,
        [Parameter(Mandatory)][AllowEmptyString()][string]$StreamKey,
        [string]$RedisHost = "127.0.0.1",
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 2000
    )

    Assert-DrillRedisCommandAllowed -Arguments $Arguments -StreamKey $StreamKey
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $connect = $client.ConnectAsync($RedisHost, $Port)
        $connected = $false
        try {
            $connected = $connect.Wait($TimeoutMs)
        } catch {
            $inner = $_.Exception.GetBaseException().Message
            throw "Redis (${RedisHost}:$Port) へ接続できません: $inner"
        }
        if (-not $connected) {
            throw "Redis (${RedisHost}:$Port) へ $TimeoutMs ms 以内に接続できません"
        }
        $stream = $client.GetStream()
        $stream.ReadTimeout = $TimeoutMs
        $stream.WriteTimeout = $TimeoutMs
        $bytes = ConvertTo-RespCommand -Arguments $Arguments
        $stream.Write($bytes, 0, $bytes.Length)
        return Read-RespReply -Stream $stream
    } finally {
        $client.Dispose()
    }
}

function Get-DrillPendingCount {
    <#
    .SYNOPSIS
        XPENDING の要約の応答から、未 ack の件数だけを読む。

    .DESCRIPTION
        要約は [件数, 最小の ID, 最大の ID, consumer ごとの件数] の配列。consumer の名前には端末名が入るので読まない。

    .PARAMETER Reply
        Read-RespReply の結果。

    .OUTPUTS
        long。読めなければ（エラーの応答、group がないなど）$null
    #>
    param([Parameter(Mandatory)]$Reply)

    if ($Reply.Kind -ne "array" -or @($Reply.Value).Count -lt 1) {
        return $null
    }
    $first = @($Reply.Value)[0]
    if ($first.Kind -ne "integer") {
        return $null
    }
    return [long]$first.Value
}

function Get-DrillRunId {
    <#
    .SYNOPSIS
        INFO server の応答から run_id だけを読む。

    .DESCRIPTION
        run_id は Redis のプロセスが起動するたびに変わる値。再起動の前後で比べて、XADD の向き先の Redis が
        本当に再起動されたか（consumer の接続が本当に切れたか）を確かめる。

    .PARAMETER Reply
        Read-RespReply の結果。

    .OUTPUTS
        string。読めなければ $null
    #>
    param([Parameter(Mandatory)]$Reply)

    if ($Reply.Kind -ne "string" -or "$($Reply.Value)" -notmatch '(?m)^run_id:([0-9a-fA-F]+)\s*$') {
        return $null
    }
    return $Matches[1]
}

function Write-DrillRedisLiveness {
    <#
    .SYNOPSIS
        Redis が応答するかを確かめ、応答しなければ戻し方を表示する。

    .DESCRIPTION
        WHY: docker compose restart は止めてから起動するので、その間に Ctrl+C や時間切れで抜けると、Redis が
        止まったまま残ることがある。止まったままだと、次に配信を始めるまで正史も HUD も動かない。
        戻す操作は表示だけにする（ドリルの外の状態を勝手に変えない）。

    .PARAMETER Ping
        Redis へ PING を送り、PONG なら真を返す処理（例外は応答なし）。

    .OUTPUTS
        bool（応答したか）
    #>
    param([Parameter(Mandatory)][scriptblock]$Ping)

    $alive = $false
    try {
        $alive = [bool](& $Ping)
    } catch {
        $alive = $false
    }
    if (-not $alive) {
        Write-Host "[FAIL] Redis が応答しません。aibyss-workspace で docker compose up -d redis を流して戻してください" -ForegroundColor Red
    }
    return $alive
}

function Test-DrillTimeline {
    <#
    .SYNOPSIS
        C2 の timeline が、XADD に成功した event をすべて正しく持っているかを判定する。

    .DESCRIPTION
        判定すること（どれかに当たれば Problems に積む）:
          - XADD に成功した event が、すべて timeline にある（C2 が取りこぼしていない）
          - 同じ event_id が 2 回以上ない（C2 は 1 回だけ保存する）
          - timeline の tts.done ごとに、links にそれを持つ hud.caption がある（V2 が字幕を作った）
          - XADD に成功した event の stream_idx が、XADD の順に増えている（C2 は Redis の順に保存する）
          - stream_idx が 0 からの連番
        同じ tts.done の字幕が 2 件以上あるのは Notes に積む（失敗にしない）。
        WHY: V2 は字幕の publish の後で ack を落とすと、つなぎ直した後に同じ tts.done から作り直す
        （取りこぼさない側に倒す設計）。重複は見た目の問題で、取りこぼしではない。

        XADD が失敗と報告したが Redis には入っていた event（応答の前に接続が切れたもの）は、成功の一覧に
        ないが timeline にはある。順番と取りこぼしの判定からは外し、字幕と連番の判定には含める。

    .PARAMETER Events
        timeline の events（stream_id で絞ったもの）。

    .PARAMETER Published
        XADD に成功した event（New-DrillEvent の結果）の、送った順の一覧。

    .OUTPUTS
        PSCustomObject（Problems, Notes）。どちらも文字列の配列
    #>
    param(
        [AllowEmptyCollection()][object[]]$Events = @(),
        [AllowEmptyCollection()][object[]]$Published = @()
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()

    $byId = @{}
    $duplicateIds = 0
    foreach ($event in $Events) {
        $id = [string]$event.event_id
        if ($byId.ContainsKey($id)) {
            $duplicateIds++
            continue
        }
        $byId[$id] = $event
    }
    if ($duplicateIds -gt 0) {
        $problems.Add("同じ event_id が 2 回以上保存されています: $duplicateIds 件")
    }

    $missing = @($Published | Where-Object { -not $byId.ContainsKey([string]$_["event_id"]) })
    if ($missing.Count -gt 0) {
        $breakdown = @($missing | Group-Object { $_["type"] } | ForEach-Object { "$($_.Name) $($_.Count)" }) -join ", "
        $problems.Add("XADD に成功した $($Published.Count) 件のうち $($missing.Count) 件が C2 にありません ($breakdown)")
    }

    $ttsDone = @($Events | Where-Object { $_.type -eq "tts.done" })
    $captions = @($Events | Where-Object { $_.type -eq "hud.caption" -and $_.PSObject.Properties["links"] })
    $withoutCaption = 0
    $doubled = 0
    foreach ($tts in $ttsDone) {
        $count = @($captions | Where-Object { @($_.links) -contains $tts.event_id }).Count
        if ($count -eq 0) {
            $withoutCaption++
        } elseif ($count -gt 1) {
            $doubled++
        }
    }
    if ($withoutCaption -gt 0) {
        $problems.Add("hud.caption のない tts.done が $withoutCaption 件あります (全 $($ttsDone.Count) 件)")
    }
    if ($doubled -gt 0) {
        $notes.Add("字幕が 2 件以上ある tts.done が $doubled 件あります (V2 がつなぎ直した後に作り直した分)")
    }

    $order = @($Published | Where-Object { $byId.ContainsKey([string]$_["event_id"]) } | ForEach-Object { [long]$byId[[string]$_["event_id"]].stream_idx })
    for ($i = 1; $i -lt $order.Count; $i++) {
        if ($order[$i] -le $order[$i - 1]) {
            $problems.Add("stream_idx の順が XADD の順と違います (XADD の $i 件目と $($i + 1) 件目)")
            break
        }
    }

    $indices = @($byId.Values | ForEach-Object { [long]$_.stream_idx } | Sort-Object)
    for ($i = 0; $i -lt $indices.Count; $i++) {
        if ($indices[$i] -ne $i) {
            $problems.Add("stream_idx が 0 からの連番ではありません ($i 番目が $($indices[$i]))")
            break
        }
    }

    return [pscustomobject]@{ Problems = $problems.ToArray(); Notes = $notes.ToArray() }
}

function Send-DrillEvent {
    <#
    .SYNOPSIS
        event を 1 件 XADD し、成否を返す。例外は失敗として受け止める。

    .PARAMETER Publish
        event を受け取り、XADD できたら真を返す処理（例外は失敗）。

    .PARAMETER Event
        New-DrillEvent の結果。

    .OUTPUTS
        bool
    #>
    param(
        [Parameter(Mandatory)][scriptblock]$Publish,
        [Parameter(Mandatory)]$Event
    )

    try {
        return [bool](& $Publish $Event)
    } catch {
        return $false
    }
}

function Invoke-RedisRestartDrill {
    <#
    .SYNOPSIS
        試験の event を流しながら Redis を再起動し、C2 と V2 が追いついたかを判定する。

    .DESCRIPTION
        段取り:
          1. 再起動の前に TripletsBefore 組を流す（全部 XADD できなければ前提の誤りとして止める）
          2. 再起動を始め、終わるまで IntervalMs おきに流し続ける（この間の失敗は数えるだけ）
          3. 再起動の後に、3 件とも XADD できた組が TripletsAfter 組になるまで流す
          4. XADD の向き先の Redis の run_id が、最初と変わったか（本当に再起動されたか）
          5. C2 の timeline を、判定が通るか VerifyTimeoutSec まで読み直す（Test-DrillTimeline）
          6. 各 group の XPENDING が 0 になるまで待つ
          7. V2 の PID が最初と同じか（V2 が落ちて起動し直されていない）
        外とのやり取りはすべて引数の処理で受ける。WHY: 実の Redis を止めずに、段取りと判定をテストで通すため。
        WHY 4: XADD の向き先が compose の redis でなければ（別のポートの Redis など）、再起動しても consumer は
        何も経験しないまま PASS してしまう。再起動が一瞬で終わって XADD が 1 件も失敗しなかったときも、run_id が
        変わっていれば consumer の接続は切れている。

    .PARAMETER StreamId
        このドリルの stream_id。

    .PARAMETER Publish
        event を受け取り、XADD できたら真を返す処理。

    .PARAMETER StartRestart
        再起動を始め、進み具合を問い合わせる手がかり（ハンドル）を返す処理。始められなければ $null。

    .PARAMETER PollRestart
        ハンドルを受け取り、再起動中なら $null、終わったら PSCustomObject（Ok, Reason）を返す処理。

    .PARAMETER ReadTimeline
        timeline の events を返す処理。読めなければ $null。

    .PARAMETER ReadPending
        group の名前を受け取り、XPENDING の件数を返す処理。読めなければ $null。

    .PARAMETER GetV2Pid
        V2 の PID を返す処理。見つからなければ $null。

    .PARAMETER ReadRunId
        XADD の向き先の Redis の run_id を返す処理。読めなければ $null。

    .PARAMETER Groups
        XPENDING を見る group。

    .PARAMETER TripletsBefore
        再起動の前に流す組の数。

    .PARAMETER TripletsAfter
        再起動の後に、3 件とも XADD できた組がこの数になるまで流す。

    .PARAMETER IntervalMs
        XADD の間隔。

    .PARAMETER RestartTimeoutSec
        再起動が終わるのを待つ上限。

    .PARAMETER AfterTimeoutSec
        再起動の後に XADD が通るようになるのを待つ上限。

    .PARAMETER VerifyTimeoutSec
        timeline と XPENDING が揃うのを待つ上限。

    .PARAMETER PollMs
        timeline と XPENDING を読み直す間隔。

    .PARAMETER Sleep
        ミリ秒を受け取って待つ処理（テストでは時計を進めるだけにする）。

    .PARAMETER Now
        今の時刻を返す処理。

    .OUTPUTS
        PSCustomObject（ExitCode, Problems, Notes, Published, FailedPublishes, PidBefore, PidAfter）。ExitCode は 0 か 1
    #>
    param(
        [Parameter(Mandatory)][string]$StreamId,
        [Parameter(Mandatory)][scriptblock]$Publish,
        [Parameter(Mandatory)][scriptblock]$StartRestart,
        [Parameter(Mandatory)][scriptblock]$PollRestart,
        [Parameter(Mandatory)][scriptblock]$ReadTimeline,
        [Parameter(Mandatory)][scriptblock]$ReadPending,
        [Parameter(Mandatory)][scriptblock]$GetV2Pid,
        [Parameter(Mandatory)][scriptblock]$ReadRunId,
        [string[]]$Groups = @("cg-c2-dev", "cg-v2"),
        [int]$TripletsBefore = 3,
        [int]$TripletsAfter = 3,
        [int]$IntervalMs = 250,
        [int]$RestartTimeoutSec = 60,
        [int]$AfterTimeoutSec = 60,
        [int]$VerifyTimeoutSec = 90,
        [int]$PollMs = 1000,
        [scriptblock]$Sleep = { param($Milliseconds) Start-Sleep -Milliseconds $Milliseconds },
        [scriptblock]$Now = { Get-Date }
    )

    $problems = [System.Collections.Generic.List[string]]::new()
    $notes = [System.Collections.Generic.List[string]]::new()
    $published = [System.Collections.Generic.List[object]]::new()
    $failedPublishes = 0
    $tripletIndex = 0

    $finish = {
        param([int]$Code)
        return [pscustomobject]@{
            ExitCode        = $Code
            Problems        = $problems.ToArray()
            Notes           = $notes.ToArray()
            Published       = $published.Count
            FailedPublishes = $failedPublishes
            PidBefore       = $pidBefore
            PidAfter        = $pidAfter
        }
    }

    $pidAfter = $null
    $pidBefore = & $GetV2Pid
    if ($null -eq $pidBefore) {
        $problems.Add("V2 の PID が分かりません。V2 が動いているかを確かめてください")
        return & $finish 1
    }
    $runIdBefore = & $ReadRunId
    if (-not $runIdBefore) {
        $problems.Add("Redis の run_id を読めません (INFO server)。再起動したかを確かめられないので、流しません")
        return & $finish 1
    }

    # 1. 再起動の前
    Write-Host "  再起動の前: $TripletsBefore 組を流します" -ForegroundColor Cyan
    for ($i = 0; $i -lt $TripletsBefore; $i++) {
        foreach ($event in (New-DrillTriplet -StreamId $StreamId -Index $tripletIndex)) {
            if (-not (Send-DrillEvent -Publish $Publish -Event $event)) {
                $problems.Add("再起動の前に XADD できません。Redis が動いているかを確かめてください (再起動はしていません)")
                return & $finish 1
            }
            $published.Add($event)
            & $Sleep $IntervalMs
        }
        $tripletIndex++
    }

    # 2. 再起動の最中も流し続ける
    $handle = & $StartRestart
    if ($null -eq $handle) {
        $problems.Add("Redis の再起動を始められません (docker compose restart redis)")
        return & $finish 1
    }
    Write-Host "  Redis を再起動しています。その間も流し続けます" -ForegroundColor Cyan
    $restartStarted = & $Now
    $restart = $null
    while ($true) {
        $restart = & $PollRestart $handle
        if ($null -ne $restart) {
            break
        }
        if (((& $Now) - $restartStarted).TotalSeconds -gt $RestartTimeoutSec) {
            $problems.Add("Redis の再起動が $RestartTimeoutSec 秒で終わりません。docker compose ps で redis の状態を確かめてください")
            return & $finish 1
        }
        foreach ($event in (New-DrillTriplet -StreamId $StreamId -Index $tripletIndex)) {
            if (Send-DrillEvent -Publish $Publish -Event $event) {
                $published.Add($event)
            } else {
                $failedPublishes++
            }
            & $Sleep $IntervalMs
        }
        $tripletIndex++
    }
    if (-not $restart.Ok) {
        $problems.Add("Redis の再起動に失敗しました: $($restart.Reason)。止まったままなら docker compose up -d redis で戻してください")
        return & $finish 1
    }

    # 3. 再起動の後: 3 件とも通った組が TripletsAfter 組になるまで
    Write-Host "  再起動の後: 3 件とも通る組が $TripletsAfter 組になるまで流します" -ForegroundColor Cyan
    $afterStarted = & $Now
    $completeAfter = 0
    while ($completeAfter -lt $TripletsAfter) {
        if (((& $Now) - $afterStarted).TotalSeconds -gt $AfterTimeoutSec) {
            $problems.Add("再起動の後 $AfterTimeoutSec 秒たっても XADD が通りません (3 件とも通った組: $completeAfter / $TripletsAfter)")
            return & $finish 1
        }
        $allOk = $true
        foreach ($event in (New-DrillTriplet -StreamId $StreamId -Index $tripletIndex)) {
            if (Send-DrillEvent -Publish $Publish -Event $event) {
                $published.Add($event)
            } else {
                $failedPublishes++
                $allOk = $false
            }
            & $Sleep $IntervalMs
        }
        if ($allOk) {
            $completeAfter++
        }
        $tripletIndex++
    }
    Write-Host "  XADD: 成功 $($published.Count) 件 / 失敗 $failedPublishes 件 (失敗は再起動の最中の分)" -ForegroundColor Cyan

    # 4. XADD の向き先の Redis が本当に再起動されたか
    $runIdAfter = & $ReadRunId
    if (-not $runIdAfter) {
        $problems.Add("再起動の後に Redis の run_id を読めません (INFO server)")
    } elseif ($runIdAfter -eq $runIdBefore) {
        $problems.Add("XADD の向き先の Redis は再起動されていません (run_id が同じ)。-RedisHost と -RedisPort が compose の redis を指しているかを確かめてください")
    }

    # 5. C2 の timeline
    $verifyStarted = & $Now
    $timelineProblems = @()
    $timelineNotes = @()
    while ($true) {
        $events = & $ReadTimeline
        if ($null -eq $events) {
            $timelineProblems = @("C2 の /timeline を読めません")
            $timelineNotes = @()
        } else {
            $judged = Test-DrillTimeline -Events @($events) -Published $published.ToArray()
            $timelineProblems = @($judged.Problems)
            $timelineNotes = @($judged.Notes)
        }
        if ($timelineProblems.Count -eq 0 -or ((& $Now) - $verifyStarted).TotalSeconds -ge $VerifyTimeoutSec) {
            break
        }
        & $Sleep $PollMs
    }
    foreach ($problem in $timelineProblems) { $problems.Add($problem) }
    foreach ($note in $timelineNotes) { $notes.Add($note) }

    # 6. XPENDING（timeline が揃った後でも、ack が届くまで少し遅れることがある）
    foreach ($group in $Groups) {
        $pending = $null
        while ($true) {
            $pending = & $ReadPending $group
            if ($pending -eq 0 -or ((& $Now) - $verifyStarted).TotalSeconds -ge $VerifyTimeoutSec) {
                break
            }
            & $Sleep $PollMs
        }
        if ($null -eq $pending) {
            $problems.Add("$group の XPENDING を読めません")
        } elseif ($pending -ne 0) {
            $problems.Add("$group の XPENDING が $pending 件残っています (ack されていない event がある)")
        }
    }

    # 7. V2 が落ちて起動し直されていないか
    $pidAfter = & $GetV2Pid
    if ($null -eq $pidAfter) {
        $problems.Add("ドリルの後に V2 の PID が見つかりません (V2 が止まった)")
    } elseif ($pidAfter -ne $pidBefore) {
        $problems.Add("V2 の PID が変わりました ($pidBefore → $pidAfter)。V2 が終了して起動し直されています")
    }

    return & $finish $(if ($problems.Count -gt 0) { 1 } else { 0 })
}

function Start-RedisRestart {
    <#
    .SYNOPSIS
        docker compose restart redis を、終わりを待たずに始める。

    .DESCRIPTION
        WHY: 再起動の最中も XADD を流し続けるため、別のスレッドで走らせる。待ちの上限と、固まったときに
        プロセスツリーごと止める処理は Invoke-NativeCapture に任せる。redis-test には触らない（名前で redis だけを指す）。

    .PARAMETER WorkingDirectory
        docker-compose.yml のある場所。

    .PARAMETER DockerCommand
        docker のコマンド（テストでは偽物のパス）。

    .PARAMETER Environment
        docker へ渡す環境の変更。

    .PARAMETER TimeoutSec
        再起動を待つ上限。

    .OUTPUTS
        ジョブ（Get-RedisRestartResult へ渡す）
    #>
    param(
        [Parameter(Mandatory)][string]$WorkingDirectory,
        [string]$DockerCommand = "docker",
        [hashtable]$Environment = @{},
        [int]$TimeoutSec = 120
    )

    $nativeLib = Join-Path $PSScriptRoot "native.ps1"
    return Start-ThreadJob -ScriptBlock {
        param($NativeLib, $Directory, $Docker, $ChildEnvironment, $Limit)
        . $NativeLib
        Invoke-NativeCapture -FilePath $Docker -ArgumentList @("compose", "restart", "redis") -WorkingDirectory $Directory -Environment $ChildEnvironment -TimeoutSec $Limit
    } -ArgumentList $nativeLib, $WorkingDirectory, $DockerCommand, $Environment, $TimeoutSec
}

function Get-RedisRestartResult {
    <#
    .SYNOPSIS
        Start-RedisRestart のジョブが終わっていれば結果を返す。

    .PARAMETER Job
        Start-RedisRestart の戻り値。

    .OUTPUTS
        走っている間は $null。終わったら PSCustomObject（Ok, Reason）
    #>
    param([Parameter(Mandatory)]$Job)

    if ($Job.State -notin @("Completed", "Failed", "Stopped")) {
        return $null
    }
    $result = Receive-Job -Job $Job -Wait -AutoRemoveJob -ErrorAction SilentlyContinue | Select-Object -Last 1
    if ($null -eq $result -or -not $result.Started) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker コマンドを起動できません" }
    }
    if ($result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker compose restart redis が時間内に終わりません" }
    }
    if ($result.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker compose restart redis が失敗しました (exit $($result.ExitCode))" }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "" }
}
