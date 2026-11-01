#Requires -Version 7.0
# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス状態確認
# ──────────────────────────────────────────────────────────────
# 各サービスの稼働状態を表形式で表示する。C2 と V2 は /health で見るので、ポートが開いているだけで
# 実は記録していない状態も、別のモードのストリームを読んでいる状態も分かる。
# Redis は版と両ストリームの group の lag を出す。
# ──────────────────────────────────────────────────────────────

param(
    # テスト用: ポートや配置を差し替える JSON（lib/config.ps1 の Get-SuiteConfig を参照）。
    [string]$OverridesPath = ""
)

$ErrorActionPreference = "Continue"
Set-StrictMode -Version Latest

foreach ($lib in @("native", "net", "health", "config", "redis")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

$cfg = Get-SuiteConfig -ScriptsDir $PSScriptRoot -OverridesPath $OverridesPath

function Write-StatusLine {
    <#
    .SYNOPSIS
        サービス 1 行を表示する。

    .PARAMETER Name
        サービス名。

    .PARAMETER Port
        ポート（設定が読めないときは ?）。

    .PARAMETER Text
        状態の説明。

    .PARAMETER Color
        状態の色。
    #>
    param([string]$Name, $Port, [string]$Text, [string]$Color)
    Write-Host ("  {0,-18} port {1,-5} : " -f $Name, $Port) -NoNewline
    Write-Host $Text -ForegroundColor $Color
}

function Show-TcpService {
    <#
    .SYNOPSIS
        HTTP を持たないサービスを、TCP 接続の成否で表示する。

    .PARAMETER Name
        サービス名。

    .PARAMETER Port
        ポート。
    #>
    param([string]$Name, [int]$Port)
    if (Test-TcpPort -Port $Port -TimeoutMs $cfg.ConnectTimeoutMs) {
        Write-StatusLine -Name $Name -Port $Port -Text "起動" -Color Green
    } else {
        Write-StatusLine -Name $Name -Port $Port -Text "停止" -Color Gray
    }
}

function Show-VoicevoxService {
    <#
    .SYNOPSIS
        VOICEVOX を /version で表示する。固定版と違えば黄色にする。

    .PARAMETER Port
        ポート。
    #>
    param([int]$Port)
    if (-not (Test-TcpPort -Port $Port -TimeoutMs $cfg.ConnectTimeoutMs)) {
        Write-StatusLine -Name "VOICEVOX" -Port $Port -Text "停止" -Color Gray
        return
    }
    $version = Get-VoicevoxVersion -BaseUrl "http://127.0.0.1:$Port"
    if (-not $version) {
        Write-StatusLine -Name "VOICEVOX" -Port $Port -Text "起動 ※ /version に応答なし" -Color Yellow
    } elseif ($version -ne $cfg.VoicevoxVersion) {
        Write-StatusLine -Name "VOICEVOX" -Port $Port -Text "起動 ($version) ※ 固定版 $($cfg.VoicevoxVersion) と違います" -Color Yellow
    } else {
        Write-StatusLine -Name "VOICEVOX" -Port $Port -Text "起動 ($version)" -Color Green
    }
}

function Show-HealthService {
    <#
    .SYNOPSIS
        /health を持つサービスを表示し、読んだ結果を返す。

    .PARAMETER Name
        サービス名。

    .PARAMETER Port
        ポート。

    .PARAMETER Address
        接続先のアドレス。

    .PARAMETER ExpectedStream
        読んでいるはずのストリーム（Format-HealthStatusLine を参照）。

    .PARAMETER ModeStreams
        モードごとのストリーム（Format-HealthStatusLine を参照）。

    .OUTPUTS
        Get-ServiceHealth の結果。停止していれば $null
    #>
    param([string]$Name, [int]$Port, [string]$Address = "127.0.0.1", [string]$ExpectedStream = "", [hashtable]$ModeStreams = @{})
    if (-not (Test-TcpPort -Address $Address -Port $Port -TimeoutMs $cfg.ConnectTimeoutMs)) {
        Write-StatusLine -Name $Name -Port $Port -Text "停止" -Color Gray
        return $null
    }
    $health = Get-ServiceHealth -BaseUrl "http://${Address}:$Port"
    $line = Format-HealthStatusLine -Health $health -Port $Port -ExpectedStream $ExpectedStream -ModeStreams $ModeStreams
    Write-StatusLine -Name $Name -Port $Port -Text $line.Text -Color $line.Color
    return $health
}

function Show-PortProblem {
    <#
    .SYNOPSIS
        読めないポートの設定があれば、そのサービスの行に理由を表示する。

    .DESCRIPTION
        WHY: 読めない値を既定のポートへ読み替えると、そのポートの別のサービスを取り違える。接続は試さない。

    .PARAMETER Name
        サービス名。

    .PARAMETER Key
        Get-SuiteConfig の Ports のキー。

    .OUTPUTS
        bool（問題があって表示したら $true）
    #>
    param([string]$Name, [string]$Key)
    $problems = @($cfg.PortProblems | Where-Object { $_.Key -eq $Key })
    if ($problems.Count -eq 0) {
        return $false
    }
    Write-StatusLine -Name $Name -Port "?" -Text "設定が無効 ※ $($problems[0].Reason)" -Color Red
    return $true
}

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 状態" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

Show-TcpService -Name "Redis" -Port $cfg.Ports.Redis
Show-VoicevoxService -Port $cfg.Ports.Voicevox

# irodori-TTS サイドカーは opt-in 起動。未起動なら「停止」表示。
[void](Show-HealthService -Name "irodori-TTS" -Port $cfg.Ports.Irodori)

if (-not (Show-PortProblem -Name "C2 (prod)" -Key "C2Prod")) {
    [void](Show-HealthService -Name "C2 (prod)" -Port $cfg.Ports.C2Prod -ExpectedStream (Get-ServiceStreamKey -ServiceDir $cfg.C2Dir -Mode "prod"))
}
if (-not (Show-PortProblem -Name "C2 (dev)" -Key "C2Dev")) {
    [void](Show-HealthService -Name "C2 (dev)" -Port $cfg.Ports.C2Dev -ExpectedStream (Get-ServiceStreamKey -ServiceDir $cfg.C2Dir -Mode "dev"))
}

# WHY: 特定の NIC だけで待ち受けているときは 127.0.0.1 では届かない。指定があればそこを見る。
#      どちらのモードで動いているかは分からないので、両方の設定の接続先を順に試す。
$v2Streams = @{
    dev  = Get-ServiceStreamKey -ServiceDir $cfg.V2Dir -Mode "dev"
    prod = Get-ServiceStreamKey -ServiceDir $cfg.V2Dir -Mode "prod"
}
foreach ($key in @("V2Dev", "V2Prod")) {
    [void](Show-PortProblem -Name "V2 HUD" -Key $key)
}
$v2HostProblems = @(@("dev", "prod") | ForEach-Object { (Get-V2Endpoint -Config $cfg -Mode $_).HostProblem } | Where-Object { $_ } | Select-Object -Unique)
foreach ($problem in $v2HostProblems) {
    Write-StatusLine -Name "V2 HUD" -Port "?" -Text "設定が無効 ※ $problem" -Color Red
}

$v2Candidates = @(Get-V2EndpointCandidate -Config $cfg)
$v2Endpoint = $v2Candidates | Where-Object { Test-TcpPort -Address $_.Address -Port $_.Port -TimeoutMs $cfg.ConnectTimeoutMs } | Select-Object -First 1
$v2Health = $null
if ($v2Endpoint) {
    $v2Health = Show-HealthService -Name "V2 HUD" -Port $v2Endpoint.Port -Address $v2Endpoint.Address -ModeStreams $v2Streams
} elseif ($v2Candidates.Count -gt 0) {
    Write-StatusLine -Name "V2 HUD" -Port $v2Candidates[0].Port -Text "停止" -Color Gray
}

# WHY: OBS の PC が V2 へ繋がっていないことは、他のどの点検でも見えない。
#      接続元のアドレスは V2 も返さない（認証なしで LAN に出ているため）ので、数だけを出す。
if ($v2Health) {
    $wsClients = Get-WsClientCount -Health $v2Health
    if ($wsClients) {
        $obsColor = if ($v2Endpoint.IsLan -and $wsClients.Lan -eq 0) { "Yellow" } else { "Gray" }
        Write-Host "    OBS などからの接続 : $($wsClients.Lan) 件 (同じ機械から $($wsClients.Loopback) 件)" -ForegroundColor $obsColor
        if ($v2Endpoint.IsLan -and $wsClients.Lan -eq 0) {
            Write-Host "    OBS を別の PC で動かしているなら、README の確認手順を見てください" -ForegroundColor Yellow
        }
    }
}

Write-Host ""
Write-Host "Redis:" -ForegroundColor Cyan
$redisInfo = Invoke-RedisReadOnly -Command @("INFO", "server") -WorkingDirectory $cfg.WsDir
if (-not $redisInfo.Ok) {
    Write-Host "  読めません: $($redisInfo.Reason)" -ForegroundColor Gray
} else {
    $redisVersion = ConvertFrom-RedisInfoVersion -Text $redisInfo.Output
    Write-Host "  redis_version : $(if ($redisVersion) { $redisVersion } else { '不明' })" -ForegroundColor Gray
    foreach ($stream in $cfg.Streams) {
        $xlen = Invoke-RedisReadOnly -Command @("XLEN", $stream) -WorkingDirectory $cfg.WsDir
        $count = if ($xlen.Ok) { ConvertFrom-RedisInteger -Text $xlen.Output } else { $null }
        Write-Host "  $stream : XLEN $(if ($null -ne $count) { $count } else { '不明' })" -ForegroundColor Gray

        $groupInfo = Invoke-RedisReadOnly -Command @("XINFO", "GROUPS", $stream) -WorkingDirectory $cfg.WsDir
        # WHY: if の結果は要素が 1 つだと配列でなくなるので、全体を @() で包む。
        $groups = @(if ($groupInfo.Ok) { ConvertFrom-XInfoGroups -Text $groupInfo.Output })
        if ($groups.Count -eq 0) {
            Write-Host "    group なし" -ForegroundColor Gray
        }
        foreach ($group in $groups) {
            # lag が残っているのは、読み手が追いついていないとき。止まっていれば増え続ける。
            $lagText = if ($null -ne $group.Lag) { $group.Lag } else { "不明" }
            $lagColor = if ($null -eq $group.Lag -or $group.Lag -gt 0) { "Yellow" } else { "Gray" }
            Write-Host ("    {0,-14} lag {1} / pending {2} / consumers {3}" -f $group.Name, $lagText, $group.Pending, $group.Consumers) -ForegroundColor $lagColor
        }
    }
}

Write-Host ""

# Docker container 状態 (おまけ)
Write-Host "Docker container:" -ForegroundColor Cyan
$dockerPs = Invoke-NativeCapture -FilePath "docker" -ArgumentList @("ps", "--format", "  {{.Names}}: {{.Status}}") -TimeoutSec 20
$containers = @()
if ($dockerPs.Started -and $dockerPs.ExitCode -eq 0) {
    $containers = @($dockerPs.StdOut -split "\r?\n" | Where-Object { $_ -match "voicevox|redis|aibyss" })
}
if ($containers.Count -gt 0) {
    $containers | ForEach-Object { Write-Host $_ -ForegroundColor Gray }
} else {
    Write-Host "  (関連 container なし)" -ForegroundColor Gray
}
Write-Host ""
