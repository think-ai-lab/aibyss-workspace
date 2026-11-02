# ──────────────────────────────────────────────────────────────
# HTTP の /health と /version を読む部品
# ──────────────────────────────────────────────────────────────
# /health の契約（stream はそのプロセスが読むストリームの名前で、秘匿値ではない）:
#   C2: 200 {"status":"ok","stream":s,"last_read_age_sec":n} / 200 {"status":"disabled","stream":s}
#       503 {"status":"degraded","stream":s,"reason":"consumer_stopped|consumer_stale|append_failing","last_read_age_sec":n|null}
#   V2: 200 {"status":"ok","stream":s,"ws_clients":{...}} / 200 {"status":"disabled","stream":s,"ws_clients":{...}}
#       503 {"status":"degraded","stream":s,"redis":{"sub":bool,"pub":bool},"consumer":"running|stale|stopped","ws_clients":{...}}
#   ws_clients は {"total":n,"loopback":a,"lan":b}。接続元のアドレスは返さない。

function Get-JsonProperty {
    <#
    .SYNOPSIS
        ConvertFrom-Json の結果からプロパティを読む。なければ $null を返す。

    .DESCRIPTION
        WHY: StrictMode では存在しないプロパティの参照が例外になる。相手の応答が契約と違うときに
        スクリプトごと落ちず、「応答がおかしい」と判定できるようにする。

    .PARAMETER Object
        読み取り元。$null でもよい。

    .PARAMETER Name
        プロパティ名。

    .OUTPUTS
        値または $null
    #>
    param($Object, [Parameter(Mandatory)][string]$Name)

    if ($null -eq $Object) {
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) {
        return $property.Value
    }
    return $null
}

function Invoke-LocalHttpGet {
    <#
    .SYNOPSIS
        URL を GET して、HTTP の状態コードと本文を返す。

    .DESCRIPTION
        4xx や 5xx でも例外にせず、そのまま返す。503 の本文に理由が入っているため。

    .PARAMETER Url
        取得先。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        PSCustomObject（StatusCode, Content）。繋がらなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [int]$TimeoutSec = 2
    )

    $ProgressPreference = "SilentlyContinue"
    try {
        # WHY: -NoProxy は、社内プロキシなどの設定で loopback への要求が外へ出ないようにするため。
        $response = Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -SkipHttpErrorCheck -NoProxy -ErrorAction Stop
    } catch {
        return $null
    }

    $content = $response.Content
    if ($content -is [byte[]]) {
        $content = [System.Text.Encoding]::UTF8.GetString($content)
    }
    return [pscustomobject]@{ StatusCode = [int]$response.StatusCode; Content = [string]$content }
}

function Get-ServiceHealth {
    <#
    .SYNOPSIS
        サービスの /health を取得し、状態へ読み替える。

    .PARAMETER BaseUrl
        サービスのベース URL（例: http://127.0.0.1:8101）。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        PSCustomObject（State, StatusCode, Body）。State は次のいずれか。
          ok          200 で status が ok
          disabled    200 で status が disabled（REDIS_URL が空で、バスを読んでいない）
          degraded    503 で status が degraded
          unexpected  応答はあるが契約と違う（/health のない古いプロセスなど）
          unreachable 応答がない
    #>
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 2
    )

    $response = Invoke-LocalHttpGet -Url "$($BaseUrl.TrimEnd('/'))/health" -TimeoutSec $TimeoutSec
    if (-not $response) {
        return [pscustomobject]@{ State = "unreachable"; StatusCode = $null; Body = $null }
    }

    $body = $null
    try {
        $body = $response.Content | ConvertFrom-Json -ErrorAction Stop
    } catch {
        $body = $null
    }

    $status = Get-JsonProperty -Object $body -Name "status"
    $state = switch ("$($response.StatusCode)/$status") {
        "200/ok"       { "ok" }
        "200/disabled" { "disabled" }
        "503/degraded" { "degraded" }
        default        { "unexpected" }
    }
    return [pscustomobject]@{ State = $state; StatusCode = $response.StatusCode; Body = $body }
}

function Wait-ServiceHealth {
    <#
    .SYNOPSIS
        /health が ok になるまで待ち、最後に読んだ結果を返す。

    .DESCRIPTION
        disabled を見たら待たずに返す。
        WHY: REDIS_URL が空なのは設定なので、待っても変わらない。C2 の 90 秒を待たせるだけになる。

    .PARAMETER BaseUrl
        サービスのベース URL。

    .PARAMETER TimeoutSec
        待つ上限。

    .PARAMETER PollMs
        読み直す間隔。

    .OUTPUTS
        Get-ServiceHealth の結果
    #>
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 60,
        [int]$PollMs = 500
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $health = Get-ServiceHealth -BaseUrl $BaseUrl
        if ($health.State -in @("ok", "disabled")) {
            return $health
        }
        Start-Sleep -Milliseconds $PollMs
    } while ((Get-Date) -lt $deadline)
    return $health
}

function Format-HealthDetail {
    <#
    .SYNOPSIS
        /health の結果を、人が読む 1 行の説明へまとめる。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .OUTPUTS
        string
    #>
    param([Parameter(Mandatory)]$Health)

    if ($Health.State -eq "unreachable") {
        return "応答なし"
    }

    $parts = [System.Collections.Generic.List[string]]::new()
    $parts.Add("HTTP $($Health.StatusCode)")
    foreach ($name in @("status", "stream", "reason", "last_read_age_sec", "consumer")) {
        $value = Get-JsonProperty -Object $Health.Body -Name $name
        if ($null -ne $value) {
            $parts.Add("$name=$value")
        }
    }
    $redis = Get-JsonProperty -Object $Health.Body -Name "redis"
    foreach ($name in @("sub", "pub")) {
        $value = Get-JsonProperty -Object $redis -Name $name
        if ($null -ne $value) {
            $parts.Add("redis.$name=$("$value".ToLowerInvariant())")
        }
    }
    return ($parts -join " ")
}

function Get-HealthStreamProblem {
    <#
    .SYNOPSIS
        /health の stream が期待どおりかを確かめ、違えば説明を返す。

    .DESCRIPTION
        WHY: V2 は dev と prod で同じポートを使うので、200 だけを見ると dev の V2 を残したまま prod を
        起動しても「起動完了」になり、本番の字幕と bubble が出ない。stream のない ok は、この項目を
        足す前の古いプロセスで、どのストリームを読んでいるかが分からないので問題として扱う。
        503 などの stream のない応答は、それぞれの状態の説明に任せる。

        キーがあって空なのは古いプロセスではなく、設定の誤り。
        WHY: REDIS_STREAM_KEY= と書くと、C2 も V2 も既定へ戻らず空の名前のストリームを読み、/health は ok を返す。
        古いプロセスと言うと、案内どおり起動し直しても同じ文面が出続け、本当の原因へたどり着けない。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .PARAMETER ExpectedStream
        読んでいるはずのストリーム。

    .PARAMETER Port
        サービスのポート（説明に入れる）。

    .OUTPUTS
        説明の文字列。問題がなければ $null
    #>
    param(
        [Parameter(Mandatory)]$Health,
        [Parameter(Mandatory)][string]$ExpectedStream,
        [Parameter(Mandatory)][int]$Port
    )

    $stream = Get-JsonProperty -Object $Health.Body -Name "stream"
    if ($null -ne $stream -and [string]::IsNullOrWhiteSpace("$stream")) {
        return "port $Port の REDIS_STREAM_KEY が空です。.env と .env.dev の行を確かめてください"
    }
    if ($stream) {
        # Redis のキーは大文字と小文字を区別するので、比較もそれに合わせる。
        if ("$stream" -cne $ExpectedStream) {
            return "port $Port は $stream を読んでいます (期待: $ExpectedStream)。別のモードで動いています"
        }
        return $null
    }
    if ($Health.State -eq "ok") {
        return "port $Port の /health に stream がありません。古いプロセスが動いています"
    }
    return $null
}

function Format-HealthStatusLine {
    <#
    .SYNOPSIS
        /health の結果を、status の 1 行の文面と色へ読み替える。

    .DESCRIPTION
        ExpectedStream も ModeStreams も渡さないサービス（irodori）は、stream を比べない。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .PARAMETER Port
        サービスのポート。

    .PARAMETER ExpectedStream
        モードごとにポートが分かれているサービス（C2）が読むはずのストリーム。違えば赤。

    .PARAMETER ModeStreams
        dev と prod で同じポートを使えるサービス（V2）の、モードごとのストリーム（@{ dev = ...; prod = ... }）。
        どちらの設定と一致するかを添え、どちらとも違えば黄色。

    .OUTPUTS
        PSCustomObject（Text, Color）
    #>
    param(
        [Parameter(Mandatory)]$Health,
        [Parameter(Mandatory)][int]$Port,
        [string]$ExpectedStream = "",
        [hashtable]$ModeStreams = @{}
    )

    $stream = Get-JsonProperty -Object $Health.Body -Name "stream"

    # V2 はどちらのモードでも動けるので、問題にするのは stream がないとき（古いプロセス）と空のとき（設定の誤り）だけ。
    # どちらの場合も、比べる先のどちらを渡しても説明は同じになる。
    $compareWith = if ($ExpectedStream) { $ExpectedStream } elseif ($ModeStreams.Count -gt 0 -and [string]::IsNullOrWhiteSpace("$stream")) { $ModeStreams["dev"] }
    if ($compareWith) {
        $problem = Get-HealthStreamProblem -Health $Health -ExpectedStream $compareWith -Port $Port
        if ($problem) {
            return [pscustomobject]@{ Text = "異常 ※ $problem"; Color = "Red" }
        }
    }

    switch ($Health.State) {
        "ok" {
            $text = "正常"
            $color = "Green"
            $age = Get-JsonProperty -Object $Health.Body -Name "last_read_age_sec"
            if ($null -ne $age) {
                $text += " (最後の読み取り $age 秒前)"
            }
            if ($stream) {
                $text += " stream=$stream"
            }
            if ($ModeStreams.Count -gt 0) {
                $matched = @(@("dev", "prod") | Where-Object { $ModeStreams[$_] -ceq "$stream" })
                if ($matched.Count -gt 0) {
                    $text += " ($($matched -join ' と ') の設定と一致)"
                } else {
                    $text += " ※ dev と prod のどちらの設定とも違います"
                    $color = "Yellow"
                }
            }
            return [pscustomobject]@{ Text = $text; Color = $color }
        }
        "disabled" {
            return [pscustomobject]@{ Text = "無効 ※ REDIS_URL が空で、イベントを受け取っていません"; Color = "Yellow" }
        }
        default {
            return [pscustomobject]@{ Text = "異常 ※ $(Format-HealthDetail -Health $Health)"; Color = "Red" }
        }
    }
}

function Get-WsClientCount {
    <#
    .SYNOPSIS
        V2 の /health から WebSocket の接続数を読む。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .OUTPUTS
        PSCustomObject（Total, Loopback, Lan）。読めなければ $null
    #>
    param([Parameter(Mandatory)]$Health)

    $clients = Get-JsonProperty -Object $Health.Body -Name "ws_clients"
    if ($null -eq $clients) {
        return $null
    }
    return [pscustomobject]@{
        Total    = Get-JsonProperty -Object $clients -Name "total"
        Loopback = Get-JsonProperty -Object $clients -Name "loopback"
        Lan      = Get-JsonProperty -Object $clients -Name "lan"
    }
}

function Get-VoicevoxVersion {
    <#
    .SYNOPSIS
        VOICEVOX Engine の /version を読む。

    .PARAMETER BaseUrl
        VOICEVOX のベース URL。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        版の文字列（例: 0.26.0）。応答がなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 2
    )

    $response = Invoke-LocalHttpGet -Url "$($BaseUrl.TrimEnd('/'))/version" -TimeoutSec $TimeoutSec
    if (-not $response -or $response.StatusCode -ne 200) {
        return $null
    }
    # 応答は JSON の文字列（"0.26.0"）。
    return $response.Content.Trim().Trim('"')
}

function Wait-VoicevoxVersion {
    <#
    .SYNOPSIS
        VOICEVOX が /version に答えるまで待つ。

    .PARAMETER BaseUrl
        VOICEVOX のベース URL。

    .PARAMETER TimeoutSec
        待つ上限。

    .PARAMETER PollMs
        読み直す間隔。

    .OUTPUTS
        版の文字列。上限まで答えなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$BaseUrl,
        [int]$TimeoutSec = 60,
        [int]$PollMs = 500
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        $version = Get-VoicevoxVersion -BaseUrl $BaseUrl
        if ($version) {
            return $version
        }
        Start-Sleep -Milliseconds $PollMs
    } while ((Get-Date) -lt $deadline)
    return $null
}
