# ──────────────────────────────────────────────────────────────
# スモークテストの判定と、環境の貸し借りを扱う部品
# ──────────────────────────────────────────────────────────────

$script:ProdStreamKey = "aibyss:events"
$script:ProdC2Port = 8100
$script:DevC2Port = 8101

# 親プロセスから継承すると LLM の向き先や認証を変えてしまう環境変数。
# WHY: Claude Code などのツールから起動したシェルは、ツール自身の接続先を環境変数で引き継ぐ。
#      そのまま流すと、スモークが本番とは別の接続先を叩く。
$script:InheritedLlmVars = @(
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_API_URL",
    "ANTHROPIC_AUTH_TOKEN",
    "OPENAI_BASE_URL",
    "OPENAI_API_BASE",
    "GOOGLE_GEMINI_BASE_URL"
)

function Get-SmokeTargetRefusal {
    <#
    .SYNOPSIS
        スモークの向き先を確かめ、流してはいけない理由を返す。

    .DESCRIPTION
        WHY: smoke の発話が本番のストリームへ入ると、正史に残って取り消せない。本番へ向くものは、
        -AllowProd を明示したときだけ通す。C2 とストリームの片方だけが本番を指す組み合わせは、
        イベントが C2 に届かず必ず失敗するので -AllowProd があっても止める。

    .PARAMETER C2Url
        C2 のベース URL。

    .PARAMETER StreamKey
        発行先のストリーム。

    .PARAMETER AllowProd
        本番を許可するか。

    .OUTPUTS
        理由の文字列。問題なければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$C2Url,
        [Parameter(Mandatory)][string]$StreamKey,
        [switch]$AllowProd
    )

    $c2Port = $null
    try {
        $c2Port = ([System.Uri]$C2Url).Port
    } catch {
        return "C2 の URL を読めません: $C2Url"
    }

    $isProdStream = $StreamKey -eq $script:ProdStreamKey
    $isProdC2 = $c2Port -eq $script:ProdC2Port
    if (($isProdC2 -and -not $isProdStream) -or ($c2Port -eq $script:DevC2Port -and $isProdStream)) {
        return "C2 (port $c2Port) とストリーム ($StreamKey) の組み合わせが食い違っています"
    }
    if (($isProdC2 -or $isProdStream) -and -not $AllowProd) {
        return "本番 (C2 port $c2Port / ストリーム $StreamKey) へは -AllowProd なしで流せません。smoke の発話は正史に残ります"
    }
    return $null
}

function Get-SmokeBaseEnvironment {
    <#
    .SYNOPSIS
        エミッタを流すときの環境の変更を返す。

    .DESCRIPTION
        値が $null の名前は環境から外す。

        L2_OBS_WS_URL は外さず空文字にする。
        WHY: 外すと emitter の load_dotenv が .env の値を戻し、実際の OBS へ接続して立ち絵を切り替える。
        load_dotenv は既にある名前（空でも）を上書きしない。

        LangSmith はスモークの発話を送らないように止める（どの綴りでも有効になるので全部）。

    .PARAMETER C2Url
        C2 のベース URL。RAG が別の C2 を読まないように揃える。

    .PARAMETER StreamKey
        発行先のストリーム。

    .OUTPUTS
        hashtable
    #>
    param(
        [Parameter(Mandatory)][string]$C2Url,
        [Parameter(Mandatory)][string]$StreamKey
    )

    $environment = @{
        REDIS_STREAM_KEY      = $StreamKey
        L2_C2_URL             = $C2Url
        L2_C2_URL_READONLY    = ""
        L2_OBS_WS_URL         = ""
        LANGSMITH_TRACING     = "false"
        LANGSMITH_TRACING_V2  = "false"
        LANGCHAIN_TRACING     = "false"
        LANGCHAIN_TRACING_V2  = "false"
    }
    foreach ($name in $script:InheritedLlmVars) {
        $environment[$name] = $null
    }
    return $environment
}

function Set-ProcessEnvironmentValue {
    <#
    .SYNOPSIS
        このプロセスの環境変数を 1 つ設定する。値が $null なら外す。

    .DESCRIPTION
        WHY: [Environment]::SetEnvironmentVariable へ $null を渡すと、PowerShell が空文字へ変換する。
        空の変数が残ると、SDK が base_url="" を既定へ戻さず接続エラーになるので、外すときは別の手順にする。

    .PARAMETER Name
        変数名。

    .PARAMETER Value
        値。
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        $Value = $null
    )

    if ($null -eq $Value) {
        Remove-Item -LiteralPath "Env:\$Name" -ErrorAction SilentlyContinue
    } else {
        [Environment]::SetEnvironmentVariable($Name, [string]$Value)
    }
}

function Set-ScopedEnvironment {
    <#
    .SYNOPSIS
        環境変数を変更し、元へ戻すための控えを返す。

    .DESCRIPTION
        WHY: スクリプトは呼び出したシェルと同じプロセスで動く。変更を残すと、次に同じシェルで
        run_loop を流したときに L2_USE_REAL_* が false のまま起動する。try / finally で
        Restore-ScopedEnvironment と組にして使う。

    .PARAMETER Variables
        変更する名前と値。値が $null の名前は外す。

    .OUTPUTS
        hashtable（名前と元の値）
    #>
    param([Parameter(Mandatory)][hashtable]$Variables)

    $saved = @{}
    foreach ($name in $Variables.Keys) {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
        Set-ProcessEnvironmentValue -Name $name -Value $Variables[$name]

        # WHY: 古い .NET の PowerShell では、空文字を代入すると変数が消える。消えたまま進むと
        #      load_dotenv が .env の値を戻すので、ここで止める。
        if ($null -ne $Variables[$name] -and $null -eq [Environment]::GetEnvironmentVariable($name)) {
            Restore-ScopedEnvironment -Saved $saved
            throw "環境変数 $name を空文字にできません。PowerShell 7.5 以降で流してください"
        }
    }
    return $saved
}

function Restore-ScopedEnvironment {
    <#
    .SYNOPSIS
        Set-ScopedEnvironment の控えから環境変数を元へ戻す。

    .PARAMETER Saved
        Set-ScopedEnvironment の戻り値。
    #>
    param([Parameter(Mandatory)][hashtable]$Saved)

    foreach ($name in $Saved.Keys) {
        Set-ProcessEnvironmentValue -Name $name -Value $Saved[$name]
    }
}

function Test-SmokeTimeline {
    <#
    .SYNOPSIS
        C2 の timeline が、1 往復の発話として正しいかを判定する。

    .DESCRIPTION
        全体の件数は見ない。
        WHY: bubble.update などの補助イベントは機能の追加で増える。件数で判定すると、機能を足すたびに
        赤くなるか、期待値を緩めて本当の欠落を見逃す。1 往復の芯になるイベントだけを厳密に見る。

        判定すること:
          - utterance.final, llm.final, tts.done が各 1 件
          - V2 が動いているなら、links に tts.done を持つ hud.caption が 1 件
          - stream_idx が 0 からの連番

    .PARAMETER Events
        timeline の events。

    .PARAMETER V2Running
        V2 が動いているか。

    .OUTPUTS
        問題の説明の配列。問題がなければ空
    #>
    param(
        [AllowEmptyCollection()][object[]]$Events = @(),
        [bool]$V2Running = $false
    )

    $problems = [System.Collections.Generic.List[string]]::new()

    foreach ($type in @("utterance.final", "llm.final", "tts.done")) {
        $count = @($Events | Where-Object { $_.type -eq $type }).Count
        if ($count -ne 1) {
            $problems.Add("$type が $count 件です (期待: 1 件)")
        }
    }

    if ($V2Running) {
        $ttsDone = @($Events | Where-Object { $_.type -eq "tts.done" }) | Select-Object -First 1
        $captionCount = 0
        if ($ttsDone) {
            $captions = @($Events | Where-Object { $_.type -eq "hud.caption" -and $_.PSObject.Properties["links"] -and @($_.links) -contains $ttsDone.event_id })
            $captionCount = $captions.Count
        }
        if ($captionCount -ne 1) {
            $problems.Add("links に tts.done を持つ hud.caption が $captionCount 件です (期待: 1 件)")
        }
    }

    $indices = @($Events | ForEach-Object { $_.stream_idx } | Sort-Object)
    for ($i = 0; $i -lt $indices.Count; $i++) {
        if ($indices[$i] -ne $i) {
            $problems.Add("stream_idx が 0 からの連番ではありません: $($indices -join ', ')")
            break
        }
    }

    return $problems.ToArray()
}

function Wait-SmokeTimeline {
    <#
    .SYNOPSIS
        C2 の timeline を読み直し、判定が通るか上限が来るまで待つ。

    .DESCRIPTION
        WHY: C2 と V2 はバスから非同期に読むので、エミッタが終わった時点では揃っていないことがある。
        固定の待ち時間だと、遅いときに偽の失敗になり、速いときは無駄に待つ。

    .PARAMETER C2Url
        C2 のベース URL。

    .PARAMETER StreamId
        読むストリーム ID。

    .PARAMETER V2Running
        V2 が動いているか。

    .PARAMETER TimeoutSec
        待つ上限。

    .OUTPUTS
        PSCustomObject（Reachable, Events, Problems）
    #>
    param(
        [Parameter(Mandatory)][string]$C2Url,
        [Parameter(Mandatory)][string]$StreamId,
        [bool]$V2Running = $false,
        [int]$TimeoutSec = 15
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    $url = "$($C2Url.TrimEnd('/'))/timeline?stream_id=$([uri]::EscapeDataString($StreamId))"
    do {
        $reachable = $false
        $events = @()
        try {
            $timeline = Invoke-RestMethod -Uri $url -TimeoutSec 3 -NoProxy -ErrorAction Stop
            $events = @($timeline.events)
            $reachable = $true
        } catch {
            $reachable = $false
        }
        $problems = @(Test-SmokeTimeline -Events $events -V2Running $V2Running)
        if ($reachable -and $problems.Count -eq 0) {
            break
        }
        Start-Sleep -Milliseconds 500
    } while ((Get-Date) -lt $deadline)

    return [pscustomobject]@{ Reachable = $reachable; Events = $events; Problems = $problems }
}

function Resolve-SmokeV2Url {
    <#
    .SYNOPSIS
        -V2Url を省略したときの V2 の接続先を、V2 の設定から決める。

    .DESCRIPTION
        WHY: 特定の NIC だけで待ち受ける V2 は 127.0.0.1 から見えない。固定の 127.0.0.1:3200 で探すと
        「動いていない」と読み違え、壊れた V2 でも hud.caption の判定を外して PASS してしまう。
        start と status と同じ入口の Get-V2Endpoint で、V2_HUD_HOST と V2_HUD_PORT から決める。

        どちらのモードの設定を読むかは、発行先で決める（本番のストリームなら prod、それ以外は dev）。

        ポートや V2_HUD_HOST を使えないときは、既定へ読み替えず理由を返す。
        WHY: 読み替えると、動いている V2 を「動いていない」と読んで同じ嘘になる。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER StreamKey
        発行先のストリーム。

    .OUTPUTS
        PSCustomObject（Url, Problem）。決められなければ Url は $null で、Problem に理由
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$StreamKey
    )

    $mode = if ($StreamKey -eq $script:ProdStreamKey) { "prod" } else { "dev" }
    $endpoint = Get-V2Endpoint -Config $Config -Mode $mode
    if ($endpoint.HostProblem) {
        return [pscustomobject]@{ Url = $null; Problem = $endpoint.HostProblem }
    }
    if ($null -eq $endpoint.Url) {
        $portKey = if ($mode -eq "prod") { "V2Prod" } else { "V2Dev" }
        $reason = @($Config.PortProblems | Where-Object { $_.Key -eq $portKey } | ForEach-Object { $_.Reason }) -join " / "
        return [pscustomobject]@{ Url = $null; Problem = $reason }
    }
    return [pscustomobject]@{ Url = $endpoint.Url; Problem = $null }
}

function Get-SmokeStreamProblem {
    <#
    .SYNOPSIS
        /health の stream がスモークの発行先と同じかを確かめ、違えば説明を返す。

    .DESCRIPTION
        WHY: 別のストリームを読むサービスへ発話を流しても、イベントは届かない。そのまま流すと、待ってから
        「hud.caption が来ない」と赤くなり、壊れていないサービスを疑うことになる。発話を流す前に本当の理由で止める。
        stream のない ok は、どのストリームを読んでいるか分からない古いプロセスなので、同じく止める。

    .PARAMETER Name
        サービス名（C2 / V2）。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .PARAMETER Url
        サービスのベース URL（説明に入れるポートを読む）。

    .PARAMETER StreamKey
        発行先のストリーム。

    .OUTPUTS
        説明の文字列。問題がなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)]$Health,
        [Parameter(Mandatory)][string]$Url,
        [Parameter(Mandatory)][string]$StreamKey
    )

    $problem = Get-HealthStreamProblem -Health $Health -ExpectedStream $StreamKey -Port ([int]([System.Uri]$Url).Port)
    if ($problem) {
        return "${Name}: $problem。発話は流していません。aibyss stop で止めて、このモードで起動し直してください"
    }
    return $null
}

function Get-SmokeC2DisabledReason {
    <#
    .SYNOPSIS
        C2 の /health が disabled なら、スモークを止める理由を返す。

    .DESCRIPTION
        WHY: disabled は HTTP 200 なので「200 ではありません」と言うと矛盾する。C2 は動いているので、起動の案内に
        従っても直らない。原因の REDIS_URL の空をそのまま言う。V2 と違い、C2 は判定の要なので止めること自体は変えない。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .OUTPUTS
        理由の文字列。disabled でなければ $null
    #>
    param([Parameter(Mandatory)]$Health)

    if ($Health.State -eq "disabled") {
        return "C2 の /health が disabled です。REDIS_URL が空で、イベントを受け取っていません"
    }
    return $null
}

function Resolve-SmokeV2State {
    <#
    .SYNOPSIS
        V2 の /health から、スモークでの扱いを決める。

    .DESCRIPTION
        WHY: V2 が listen 中なのに壊れていると、hud.caption の欠落を「V2 なし」と見分けられない。
        動いていないときだけ hud.caption の判定を外し、壊れているときは失敗にする。

    .PARAMETER Health
        Get-ServiceHealth の結果。

    .OUTPUTS
        running（hud.caption を判定する）/ absent（判定しない）/ broken（失敗にする）
    #>
    param([Parameter(Mandatory)]$Health)

    switch ($Health.State) {
        "ok"          { return "running" }
        "unreachable" { return "absent" }
        "disabled"    { return "absent" }
        default       { return "broken" }
    }
}
