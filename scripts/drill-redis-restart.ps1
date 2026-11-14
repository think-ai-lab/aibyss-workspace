#Requires -Version 7.5

<#
.SYNOPSIS
    A.I.byss Suite — Redis の再起動のドリル（dev だけ）

.DESCRIPTION
    dev のストリームへ試験の event（utterance.final / llm.final / tts.done の組）を 250 ms おきに XADD し、
    途中で docker compose restart redis をする。C2 と V2 が再起動なしでつなぎ直し、取りこぼしなく追いつくかを
    確かめる。Docker の再起動や Redis の更新で、歴史書と HUD が黙って止まらないことの確認に使う。

    【判定】すべて成り立てば exit 0
    - XADD に成功した event が、すべて C2 の /timeline にある（stream_idx は XADD の順で、0 からの連番）
    - tts.done ごとに hud.caption がある（V2 が字幕を作った。同じ tts.done の字幕の重複は知らせるだけ）
    - C2 と V2 の group の XPENDING が 0（ack されていない event がない）
    - V2 の PID が変わらない（Redis の障害で V2 が終了していない）
    あわせて、XADD の向き先の Redis の run_id が再起動の前後で変わったこと（本当に再起動されたこと）も確かめる。
    再起動の最中の XADD の失敗は数えるだけで、失敗にしない（L2 も同じく諦めて先へ進む）。

    【前提】揃っていなければ、何も流さずに exit 1 で止まる
    - Redis: aibyss-workspace の docker compose で起動済み（既定は 127.0.0.1:6379）
    - C2 (dev) と V2: Redis の障害から自力で戻る版（2026-11-15 以降）で起動し直してあること。
      /health が 200 で、どちらも -StreamKey のストリームを読んでいること
    - 2 つの group の XPENDING が、ドリルの前に 0 であること
    - L2 は止めておく（試験の event と発話が混ざらないように）

    【注意】
    - Redis を本当に再起動する。数秒、Redis を使うものはすべて切れる
    - 本番の C2（-ProdC2Url、既定 port 8100）が動いていれば、何にも触れずに exit 2 で止まる
      （Redis は本番と共用なので、配信中に流すと本番の正史に穴が開く）
    - 試験の event は dev のストリームと c2-dev.db に残る（stream_id は drill-<日時>、source は drill）
    - 本番のストリーム（aibyss:events）と本番の C2（port 8100）へは流さない（exit 2）
    - Redis へ送るのは PING、INFO server（run_id だけを読む）、dev のストリームへの XADD、
      XPENDING の要約（件数だけ）だけ
    - 失敗や中断（Ctrl+C）で抜けたときは、Redis が応答するかを確かめ、止まっていれば戻し方を表示する

.PARAMETER StreamKey
    XADD するストリーム（既定: dev の aibyss:events-dev）。

.PARAMETER C2Url
    C2 のベース URL（既定: dev の http://127.0.0.1:8101）。

.PARAMETER V2Url
    V2 のベース URL。省略すると V2 の設定（V2_HUD_HOST, V2_HUD_PORT）から dev の分を決める。

.PARAMETER ProdC2Url
    本番の C2 のベース URL（既定: http://127.0.0.1:8100）。ここへ TCP で繋がれば、ドリルは流さない。

.PARAMETER RedisHost
    Redis のアドレス（loopback の IP だけ。既定: 127.0.0.1）。

.PARAMETER RedisPort
    Redis のポート（既定: 6379）。

.PARAMETER C2Group
    C2 の consumer group（既定: dev の cg-c2-dev）。

.PARAMETER V2Group
    V2 の consumer group（既定: cg-v2）。

.PARAMETER TripletsBefore
    再起動の前に流す組の数（既定: 3）。

.PARAMETER TripletsAfter
    再起動の後に、3 件とも XADD できた組がこの数になるまで流す（既定: 3）。

.PARAMETER IntervalMs
    XADD の間隔（既定: 250）。

.PARAMETER VerifyTimeoutSec
    timeline と XPENDING が揃うのを待つ上限（既定: 90）。

.PARAMETER DryRun
    前提だけを確かめ、XADD も再起動もしない。

.EXAMPLE
    # 前提だけを確かめる（Redis には PING と XPENDING だけ）
    .\scripts\drill-redis-restart.ps1 -DryRun

.EXAMPLE
    # ドリルを流す（Redis を再起動する）
    .\scripts\drill-redis-restart.ps1

.NOTES
    終了コード: 0 = PASS / 1 = FAIL（前提が揃っていない場合も含む）/ 2 = 本番への実行を拒否
#>

param(
    [string]$StreamKey = "aibyss:events-dev",

    [string]$C2Url = "http://127.0.0.1:8101",

    [string]$V2Url = "",

    [string]$ProdC2Url = "http://127.0.0.1:8100",

    [string]$RedisHost = "127.0.0.1",

    [int]$RedisPort = 6379,

    [string]$C2Group = "cg-c2-dev",

    [string]$V2Group = "cg-v2",

    [int]$TripletsBefore = 3,

    [int]$TripletsAfter = 3,

    [int]$IntervalMs = 250,

    [int]$VerifyTimeoutSec = 90,

    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

foreach ($lib in @("native", "net", "health", "config", "smoke", "docker", "stop", "drill")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

# ─── カラー出力ヘルパー ──────────────────────────────────────────

function Write-Ok($msg)   { Write-Host "[OK]   $msg" -ForegroundColor Green }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }

function Find-PortOwner {
    <#
    .SYNOPSIS
        ポートで待ち受けているプロセスの PID を、ポートの一覧から探す。

    .DESCRIPTION
        一覧は持ち主を探すためだけに読む。V2 の生死は /health で見る。
        WHY: この機械の一覧は listener の行を取りこぼすことがある（State が空で返る）。行の選び方は
        lib/stop.ps1 の Select-PortOwnerId と同じにする。

    .PARAMETER Port
        ポート。

    .PARAMETER Address
        V2 の待ち受けのアドレス。

    .OUTPUTS
        PID の配列
    #>
    param(
        [Parameter(Mandatory)][int]$Port,
        [string]$Address = "127.0.0.1"
    )
    return @(Select-PortOwnerId -Rows @(Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue) -Address $Address)
}

function Get-V2ProcessId {
    <#
    .SYNOPSIS
        V2 のポートの持ち主の PID を返す。一覧が取りこぼすことがあるので、何度か読み直す。

    .PARAMETER Url
        V2 のベース URL。

    .PARAMETER Attempts
        読む回数の上限。

    .PARAMETER IntervalMs
        読み直す間隔。

    .OUTPUTS
        int。見つからないか、1 つに決まらなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$Url,
        [int]$Attempts = 20,
        [int]$IntervalMs = 150
    )

    $uri = [System.Uri]$Url
    for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
        $owners = @(Find-PortOwner -Port $uri.Port -Address $uri.Host)
        if ($owners.Count -eq 1) {
            return [int]$owners[0]
        }
        if ($owners.Count -gt 1) {
            return $null
        }
        Start-Sleep -Milliseconds $IntervalMs
    }
    return $null
}

function Read-DrillPending {
    <#
    .SYNOPSIS
        group の XPENDING の件数を読む。読めなければ $null。

    .PARAMETER Group
        consumer group。

    .OUTPUTS
        long か $null
    #>
    param([Parameter(Mandatory)][string]$Group)

    try {
        $reply = Invoke-DrillRedisCommand -Arguments @("XPENDING", $StreamKey, $Group) -StreamKey $StreamKey -RedisHost $RedisHost -Port $RedisPort
        return Get-DrillPendingCount -Reply $reply
    } catch {
        return $null
    }
}

function Read-DrillRunId {
    <#
    .SYNOPSIS
        XADD の向き先の Redis の run_id を読む。読めなければ $null。

    .OUTPUTS
        string か $null
    #>
    try {
        $reply = Invoke-DrillRedisCommand -Arguments @("INFO", "server") -StreamKey $StreamKey -RedisHost $RedisHost -Port $RedisPort
        return Get-DrillRunId -Reply $reply
    } catch {
        return $null
    }
}

function Test-DrillRedisPing {
    <#
    .SYNOPSIS
        Redis が PING に PONG を返せば真を返す。

    .OUTPUTS
        bool
    #>
    try {
        $reply = Invoke-DrillRedisCommand -Arguments @("PING") -StreamKey $StreamKey -RedisHost $RedisHost -Port $RedisPort
        return ($reply.Kind -eq "string" -and $reply.Value -eq "PONG")
    } catch {
        return $false
    }
}

function Invoke-DrillMain {
    <#
    .SYNOPSIS
        前提を確かめ、ドリルを流して終了コードを返す。

    .DESCRIPTION
        WHY: 関数へ分けているのは、途中のどこで止まっても終了コードを必ず返すため
        （スクリプト直下の return は exit 0 になってしまう）。

    .OUTPUTS
        int（終了コード）
    #>

    Write-Info "=== Redis の再起動のドリル (stream=$StreamKey) ==="

    # WHY: どこへも接続しないうちに止める。本番への誤爆は、最初に弾くのが一番安全。
    $refusal = Get-DrillRefusal -StreamKey $StreamKey -C2Url $C2Url -RedisHost $RedisHost
    if ($refusal) {
        Write-Fail $refusal
        return 2
    }
    # WHY: Redis は本番と共用。本番の C2 が動いている（配信中かもしれない）ときに再起動すると、本番の consumer が
    #      切れ、L2 が諦めた分だけ本番の正史に穴が開く。生死は TCP の接続だけで見る（HTTP も送らない）。
    $prodC2 = [System.Uri]$ProdC2Url
    if (Test-TcpPort -Address $prodC2.Host -Port $prodC2.Port -TimeoutMs 1000) {
        Write-Fail "本番の C2 ($ProdC2Url) が動いています。ドリルは本番と同じ Redis を再起動するので、本番を止めてから流してください"
        return 2
    }
    Write-Ok "向き先: C2=$C2Url / stream=$StreamKey / Redis=${RedisHost}:$RedisPort (本番の C2 は止まっています)"

    $c2Health = Get-ServiceHealth -BaseUrl $C2Url
    if ($c2Health.State -ne "ok") {
        Write-Fail "C2 の /health が 200 ではありません (${C2Url}: $(Format-HealthDetail -Health $c2Health))。何も流していません"
        return 1
    }
    $c2StreamProblem = Get-HealthStreamProblem -Health $c2Health -ExpectedStream $StreamKey -Port ([int]([System.Uri]$C2Url).Port)
    if ($c2StreamProblem) {
        Write-Fail "C2: $c2StreamProblem。何も流していません"
        return 1
    }
    Write-Ok "C2 の /health が 200 です: $C2Url"

    $resolvedV2Url = $V2Url
    if (-not $resolvedV2Url) {
        $v2Target = Resolve-SmokeV2Url -Config (Get-SuiteConfig -ScriptsDir $PSScriptRoot) -StreamKey $StreamKey
        if ($v2Target.Problem) {
            Write-Fail "V2 の接続先を決められません: $($v2Target.Problem)"
            return 1
        }
        $resolvedV2Url = $v2Target.Url
    }
    # WHY: V2 は任意ではない。字幕の判定と、V2 が落ちないことの確認がドリルの目的の半分なので。
    $v2Health = Get-ServiceHealth -BaseUrl $resolvedV2Url
    if ($v2Health.State -ne "ok") {
        Write-Fail "V2 の /health が 200 ではありません (${resolvedV2Url}: $(Format-HealthDetail -Health $v2Health))。何も流していません"
        return 1
    }
    $v2StreamProblem = Get-HealthStreamProblem -Health $v2Health -ExpectedStream $StreamKey -Port ([int]([System.Uri]$resolvedV2Url).Port)
    if ($v2StreamProblem) {
        Write-Fail "V2: $v2StreamProblem。何も流していません"
        return 1
    }
    Write-Ok "V2 の /health が 200 です: $resolvedV2Url"

    $docker = Test-DockerDaemon
    if (-not $docker.Ok) {
        Write-Fail "Docker: $($docker.Reason)"
        return 1
    }

    try {
        $pong = Invoke-DrillRedisCommand -Arguments @("PING") -StreamKey $StreamKey -RedisHost $RedisHost -Port $RedisPort
    } catch {
        Write-Fail "Redis: $($_.Exception.Message)"
        return 1
    }
    if ($pong.Kind -ne "string" -or $pong.Value -ne "PONG") {
        Write-Fail "Redis が PING に PONG を返しません ($($pong.Kind))"
        return 1
    }
    if (-not (Read-DrillRunId)) {
        Write-Fail "Redis の run_id を読めません (INFO server)。再起動したかを確かめられないので、流しません"
        return 1
    }
    Write-Ok "Redis が応答します: ${RedisHost}:$RedisPort"

    # WHY: 前から残っている未 ack があると、ドリルの後の XPENDING の判定が、ドリルと関係なく赤くなる。
    foreach ($group in @($C2Group, $V2Group)) {
        $pending = Read-DrillPending -Group $group
        if ($null -eq $pending) {
            Write-Fail "$group の XPENDING を読めません (group がないか、ストリームが違います)"
            return 1
        }
        if ($pending -ne 0) {
            Write-Fail "ドリルの前から $group の XPENDING が $pending 件あります。C2 / V2 が追いつくのを待つか、新しい版で起動し直してください"
            return 1
        }
    }
    Write-Ok "XPENDING: $C2Group 0 件 / $V2Group 0 件"

    $v2ProcessId = Get-V2ProcessId -Url $resolvedV2Url
    if ($null -eq $v2ProcessId) {
        Write-Fail "V2 の PID を 1 つに決められません ($resolvedV2Url)"
        return 1
    }
    Write-Ok "V2 の PID: $v2ProcessId"

    if ($DryRun) {
        Write-Info "-DryRun: 前提は揃っています。XADD と docker compose restart redis はしません"
        return 0
    }

    $drillStreamId = "drill-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    $workspaceDir = Split-Path -Parent $PSScriptRoot
    Write-Info "stream_id: $drillStreamId"

    $result = $null
    try {
        $result = Invoke-RedisRestartDrill -StreamId $drillStreamId `
            -Publish {
                param($DrillEvent)
                $json = $DrillEvent | ConvertTo-Json -Depth 5 -Compress
                $reply = Invoke-DrillRedisCommand -Arguments @("XADD", $StreamKey, "*", "event", $json) -StreamKey $StreamKey -RedisHost $RedisHost -Port $RedisPort -TimeoutMs 1000
                return ($reply.Kind -eq "string")
            } `
            -StartRestart { Start-RedisRestart -WorkingDirectory $workspaceDir } `
            -PollRestart { param($Handle) Get-RedisRestartResult -Job $Handle } `
            -ReadTimeline {
                try {
                    $url = "$($C2Url.TrimEnd('/'))/timeline?stream_id=$([uri]::EscapeDataString($drillStreamId))"
                    return , @((Invoke-RestMethod -Uri $url -TimeoutSec 5 -NoProxy -ErrorAction Stop).events)
                } catch {
                    return $null
                }
            } `
            -ReadPending { param($Group) Read-DrillPending -Group $Group } `
            -GetV2Pid { Get-V2ProcessId -Url $resolvedV2Url } `
            -ReadRunId { Read-DrillRunId } `
            -Groups @($C2Group, $V2Group) `
            -TripletsBefore $TripletsBefore -TripletsAfter $TripletsAfter -IntervalMs $IntervalMs `
            -VerifyTimeoutSec $VerifyTimeoutSec
    } finally {
        # WHY: 失敗や中断（Ctrl+C）で抜けたとき、再起動の途中で Redis が止まったまま残っていないかを確かめる。
        #      PASS なら最後まで XADD が通っているので確かめなくてよい。
        if ($null -eq $result -or $result.ExitCode -ne 0) {
            $null = Write-DrillRedisLiveness -Ping { Test-DrillRedisPing }
        }
    }

    Write-Info ""
    Write-Info "=== 結果 (stream_id: $drillStreamId) ==="
    Write-Info "XADD: 成功 $($result.Published) 件 / 失敗 $($result.FailedPublishes) 件"
    foreach ($note in $result.Notes) {
        Write-Warn $note
    }
    if ($result.ExitCode -eq 0) {
        Write-Ok "PASS — C2 と V2 は Redis の再起動の後も、再起動なしで追いつきました (V2 の PID $($result.PidBefore))"
    } else {
        foreach ($problem in $result.Problems) {
            Write-Fail $problem
        }
        Write-Fail "FAIL — 上の項目を確認してください"
    }
    return $result.ExitCode
}

exit (Invoke-DrillMain)
