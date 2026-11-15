# ──────────────────────────────────────────────────────────────
# Redis の状態を、許可したコマンドだけで読む部品
# ──────────────────────────────────────────────────────────────
# WHY: ストリームには実発話が、consumer の一覧には端末名が入っている。点検の出力やログへ
#      それらが混ざらないよう、INFO server / XLEN / XINFO GROUPS 以外は流せないようにする。
#      XRANGE, XREAD, XINFO STREAM, MONITOR, CONFIG GET * はここを通らない。

function Assert-RedisCommandAllowed {
    <#
    .SYNOPSIS
        Redis のコマンドが許可リストにあるかを確かめ、なければ例外にする。

    .PARAMETER Command
        コマンドと引数。

    .OUTPUTS
        なし（許可されなければ例外）
    #>
    param([Parameter(Mandatory)][string[]]$Command)

    $name = $Command[0].ToUpperInvariant()
    $allowed = switch ($name) {
        "INFO"  { $Command.Count -eq 2 -and $Command[1] -ieq "server" }
        "XLEN"  { $Command.Count -eq 2 }
        "XINFO" { $Command.Count -eq 3 -and $Command[1] -ieq "GROUPS" }
        default { $false }
    }
    if (-not $allowed) {
        throw "このコマンドは流せません: $($Command -join ' ')"
    }
}

function Invoke-RedisReadOnly {
    <#
    .SYNOPSIS
        compose の redis コンテナの redis-cli で、許可されたコマンドを 1 つ流す。

    .PARAMETER Command
        コマンドと引数。

    .PARAMETER WorkingDirectory
        docker-compose.yml のある場所。

    .OUTPUTS
        PSCustomObject（Ok, Output, Reason）
    #>
    param(
        [Parameter(Mandatory)][string[]]$Command,
        [Parameter(Mandatory)][string]$WorkingDirectory
    )

    Assert-RedisCommandAllowed -Command $Command

    $arguments = @("compose", "exec", "-T", "redis", "redis-cli", "--raw") + $Command
    $result = Invoke-NativeCapture -FilePath "docker" -ArgumentList $arguments -WorkingDirectory $WorkingDirectory -TimeoutSec 10
    if (-not $result.Started) {
        return [pscustomobject]@{ Ok = $false; Output = ""; Reason = "docker コマンドが見つかりません" }
    }
    if ($result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Output = ""; Reason = "10 秒以内に応答しません" }
    }
    if ($result.ExitCode -ne 0 -and -not (Test-RedisErrorReply -Text $result.StdOut)) {
        return [pscustomobject]@{ Ok = $false; Output = ""; Reason = "redis コンテナへ接続できません (exit $($result.ExitCode))" }
    }
    return [pscustomobject]@{ Ok = $true; Output = $result.StdOut; Reason = "" }
}

function Test-RedisErrorReply {
    <#
    .SYNOPSIS
        redis-cli の出力が Redis のエラー応答かを返す。

    .DESCRIPTION
        存在しないストリームへの XINFO GROUPS は ERR を返す。版によって redis-cli の終了コードが
        変わるので、出力の先頭で見分ける。

    .PARAMETER Text
        redis-cli の出力。

    .OUTPUTS
        bool
    #>
    param([AllowEmptyString()][string]$Text = "")
    return ($Text -match '^(ERR|NOGROUP|WRONGTYPE|NOAUTH|MISCONF|LOADING)\b')
}

function ConvertFrom-RedisInfoVersion {
    <#
    .SYNOPSIS
        INFO server の出力から redis_version だけを読む。

    .PARAMETER Text
        INFO server の出力。

    .OUTPUTS
        版の文字列。読めなければ $null
    #>
    param([AllowEmptyString()][string]$Text = "")

    if ($Text -match '(?m)^redis_version:(\S+)') {
        return $Matches[1]
    }
    return $null
}

function ConvertFrom-RedisInteger {
    <#
    .SYNOPSIS
        redis-cli --raw の 1 行の整数を読む。

    .PARAMETER Text
        出力。

    .OUTPUTS
        long。読めなければ $null
    #>
    param([AllowEmptyString()][string]$Text = "")

    $trimmed = $Text.Trim()
    if ($trimmed -match '^\d+$') {
        return [long]$trimmed
    }
    return $null
}

function ConvertFrom-XInfoGroups {
    <#
    .SYNOPSIS
        redis-cli --raw の XINFO GROUPS の出力を読む。

    .DESCRIPTION
        --raw は入れ子の配列も 1 行 1 値で平らに出す。キーと値の順に並ぶので 2 行ずつ読む。
        lag が nil のときは値が空行になる（履歴の削除などで Redis が計算できないとき）。

    .PARAMETER Text
        XINFO GROUPS の出力。

    .OUTPUTS
        PSCustomObject（Name, Consumers, Pending, Lag）の配列。Lag は不明なら $null。
        ストリームがなければ空。
    #>
    param([AllowEmptyString()][string]$Text = "")

    if (-not $Text.Trim() -or (Test-RedisErrorReply -Text $Text)) {
        return @()
    }

    $lines = $Text -split "\r?\n"
    $groups = [System.Collections.Generic.List[pscustomobject]]::new()
    $current = $null
    for ($i = 0; $i + 1 -lt $lines.Count; $i += 2) {
        $key = $lines[$i].Trim()
        $value = $lines[$i + 1].Trim()
        if ($key -eq "name") {
            $current = [pscustomobject]@{ Name = $value; Consumers = $null; Pending = $null; Lag = $null }
            $groups.Add($current)
            continue
        }
        if ($null -eq $current) {
            continue
        }
        switch ($key) {
            "consumers" { $current.Consumers = ConvertFrom-RedisInteger -Text $value }
            "pending"   { $current.Pending = ConvertFrom-RedisInteger -Text $value }
            "lag"       { $current.Lag = ConvertFrom-RedisInteger -Text $value }
        }
    }
    return $groups.ToArray()
}
