# ──────────────────────────────────────────────────────────────
# HTTP の /health と /version を読む部品
# ──────────────────────────────────────────────────────────────
# /health の契約:
#   C2: 200 {"status":"ok","last_read_age_sec":n} / 200 {"status":"disabled"}
#       503 {"status":"degraded","reason":"consumer_stopped|consumer_stale","last_read_age_sec":n|null}
#   V2: 200 {"status":"ok","ws_clients":{...}} / 200 {"status":"disabled","ws_clients":{...}}
#       503 {"status":"degraded","redis":{"sub":bool,"pub":bool},"consumer":"running|stopped","ws_clients":{...}}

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
        if ($health.State -eq "ok") {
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
    foreach ($name in @("status", "reason", "last_read_age_sec", "consumer")) {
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
