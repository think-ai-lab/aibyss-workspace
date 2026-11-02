#Requires -Version 7.5
# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス一括起動
# ──────────────────────────────────────────────────────────────
# Redis → VOICEVOX → C2 → V2 の順で起動し、全部が本当に動いているかを確かめて、
# 成否を終了コードと赤い一覧で返す（0 件なら exit 0、1 件以上なら exit 1）。
#
# C2/V2 は別 PowerShell ウィンドウで起動 (ログがウィンドウごとに見える)。
# L2 (run_loop) はこのスクリプトでは起動しない (手動起動)。
#
# -DryRun を付けると、窓を開かず docker の状態も変えずに、何をするかと判定だけを出す。
# 判定のために接続は試すので、動いているサービスの確認にも使える。
#
# WHY: 7.5 を求めるのは、C2 と V2 の run スクリプトが 7.5 を求めるから。古い版のまま窓を開くと窓の中で落ち、
#      ここからは上限まで待って「応答なし」としか言えない。
#
# 通常は aibyss.ps1 から呼び出されるが直接実行も可能。
# ──────────────────────────────────────────────────────────────

param(
    [ValidateSet("dev", "prod")]
    [string]$Mode = "dev",
    [switch]$NoVoicevox,
    [switch]$Irodori,
    [switch]$DryRun,
    # テスト用: ポートや配置を差し替える JSON（lib/config.ps1 の Get-SuiteConfig を参照）。
    [string]$OverridesPath = ""
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

foreach ($lib in @("native", "net", "health", "failures", "ports", "docker", "config", "services")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

$cfg = Get-SuiteConfig -ScriptsDir $PSScriptRoot -OverridesPath $OverridesPath
$failures = New-FailureList

# ── モード別の期待ポート / スクリプト名 ──
$RunScript = Get-RunScriptName -Mode $Mode
$ModeEnvFile = if ($Mode -eq "dev") { ".env.dev" } else { ".env" }
$C2Port = if ($Mode -eq "dev") { $cfg.Ports.C2Dev } else { $cfg.Ports.C2Prod }

# WHY: V2 のアドレスとポートはモードごとに違うことがある（OBS を別の PC で動かすときは V2 だけを LAN へ出す）。
$V2Endpoint = Get-V2Endpoint -Config $cfg -Mode $Mode
$V2Port = $V2Endpoint.Port
$V2Address = $V2Endpoint.Address

# 動いているはずのポートを手順ごとに積み、最後の loopback の確認で使う。
$RunningPorts = [System.Collections.Generic.List[int]]::new()

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 起動 ($Mode モード)$(if ($DryRun) { ' [dry-run]' })" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

# ─── 共通ヘルパー ─────────────────────────────────────────────

function Exit-WithFailureReport {
    <#
    .SYNOPSIS
        失敗の一覧を赤で表示し、exit 1 で終わる。
    #>
    $title = if ($DryRun) { "判定: 問題があります (dry-run のため何も起動していません)" } else { "起動できていません" }
    Write-FailureReport -List $failures -Title $title
    exit 1
}

function Start-ServiceWindow {
    <#
    .SYNOPSIS
        別 PowerShell ウィンドウでサービス起動スクリプトを実行する。

    .PARAMETER WindowTitle
        ウィンドウのタイトル。stop-services.ps1 はこのタイトルで窓を見つける。

    .PARAMETER ScriptPath
        ウィンドウで実行するスクリプト。
    #>
    param(
        [string]$WindowTitle,
        [string]$ScriptPath
    )
    $shellArgs = Get-ServiceWindowArgument -WindowTitle $WindowTitle -ScriptPath $ScriptPath
    Start-Process $PwshPath -ArgumentList $shellArgs | Out-Null
}

# ─── 0. 前提 (ポートの設定 / pwsh / docker) ───────────────────

# WHY: そのモードのポートが読めないまま既定へ読み替えると、そのポートの別のサービスを取り違える。何かを動かす前に止める。
#      使わないモードの値では止めない。dev の書き損じで、配信の直前に本番を起動できなくなるのは、正常なのに止める赤。
$ModePortKeys = if ($Mode -eq "dev") { @("C2Dev", "V2Dev") } else { @("C2Prod", "V2Prod") }
foreach ($problem in $cfg.PortProblems) {
    if ($problem.Key -in $ModePortKeys) {
        Add-Failure -List $failures -Name $problem.Service -Reason $problem.Reason
    } else {
        Write-Host "  $($problem.Service): $($problem.Reason)。このモードでは使わないので続けます" -ForegroundColor Yellow
    }
}
if ($failures.Count -gt 0) {
    Exit-WithFailureReport
}

# WHY: 各サービスの窓は pwsh で開く。Windows PowerShell 5.1 へ落とすと、BOM のない UTF-8 の .ps1 を
#      読めずに呼び先が構文エラーになり、窓の中で落ちるだけで原因が見えなくなる。
$PwshPath = (Get-Command $cfg.PwshCommand -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1)?.Source
if (-not $PwshPath) {
    Add-Failure -List $failures -Name "pwsh" -Reason "PowerShell 7 (pwsh) が PATH にありません。Windows PowerShell 5.1 では各サービスのスクリプトを読めないので、代わりには使いません" -Detail @("winget install Microsoft.PowerShell で入れてから流し直してください")
    Exit-WithFailureReport
}

Write-Host "[0/4] Docker を確認..." -ForegroundColor Yellow
$dockerState = Test-DockerDaemon
if (-not $dockerState.Ok) {
    Add-Failure -List $failures -Name "Docker" -Reason $dockerState.Reason
    Add-Failure -List $failures -Name "Redis" -Reason "Docker が使えないので起動できません"
    Exit-WithFailureReport
}
Write-Host "  Docker 応答あり" -ForegroundColor Green

# ─── 1. Redis (docker compose) ────────────────────────────────

# WHY: 6379 が開いているだけではスキップしない。--wait が healthcheck の結果まで待つので、
#      毎回流しても既に動いていれば何も変えず、動いていなければ起動し、壊れていれば失敗を返す。
Write-Host "[1/4] Redis (docker compose)..." -ForegroundColor Yellow
$composeArguments = @("compose", "up", "-d", "--wait", "--wait-timeout", "$($cfg.RedisWaitSec)", "redis")
if ($DryRun) {
    Write-DryRunLine "docker $($composeArguments -join ' ') を実行します"
    if (Test-TcpPort -Port $cfg.Ports.Redis -TimeoutMs $cfg.ConnectTimeoutMs) {
        $RunningPorts.Add($cfg.Ports.Redis)
    } else {
        # WHY: 除外レンジのポートは本番の start の compose up で必ず赤くなる。VOICEVOX や C2 と同じく予告する。
        $redisNote = @(Get-ExcludedPortNote -Port $cfg.Ports.Redis)
        if ($redisNote.Count -gt 0) {
            Add-Failure -List $failures -Name "Redis" -Reason "起動しても bind できません" -Detail $redisNote
        }
    }
} else {
    $composeExitCode = Invoke-DockerStreaming -ArgumentList $composeArguments -WorkingDirectory $cfg.WsDir
    if ($composeExitCode -ne 0) {
        Add-Failure -List $failures -Name "Redis" -Reason "docker compose up が失敗しました (exit $composeExitCode)" -Detail @(Get-ExcludedPortNote -Port $cfg.Ports.Redis)
        # WHY: Redis がなければ C2 / V2 の判定は連鎖の赤になるので、失敗を集計せずここで止める。
        Exit-WithFailureReport
    }
    Write-Host "  Redis 起動確認 (healthcheck)" -ForegroundColor Green
    $RunningPorts.Add($cfg.Ports.Redis)
}

# ─── 2. VOICEVOX (docker) ─────────────────────────────────────

if (-not $NoVoicevox) {
    Write-Host "[2/4] VOICEVOX (docker)..." -ForegroundColor Yellow
    $voicevoxOutcome = Invoke-VoicevoxStep -Config $cfg -Failures $failures -DryRun:$DryRun
    if ($voicevoxOutcome -in @("running", "started")) {
        $RunningPorts.Add($cfg.Ports.Voicevox)
    }
} else {
    Write-Host "[2/4] VOICEVOX: スキップ (-NoVoicevox 指定)" -ForegroundColor Gray
}

# ─── 2.5. irodori-TTS サイドカー (opt-in、別ウィンドウ) ────────────
# irodori は GPU を使う Python プロセス (docker ではない) なので、C2/V2 と同じ
# 「別ウィンドウ + /health で確認」パターンで起動する。-Irodori 指定時のみ。

if ($Irodori) {
    Write-Host "[irodori-TTS] サイドカーを別ウィンドウで起動 (opt-in)..." -ForegroundColor Yellow
    $irodoriScript = Join-Path $cfg.L2Dir "scripts\run_irodori_sidecar.ps1"
    [void](Invoke-HttpServiceStep -Name "irodori-TTS" -Port $cfg.Ports.Irodori -Failures $failures -ScriptLabel ([System.IO.Path]::GetRelativePath($cfg.RepoRoot, $irodoriScript)) `
        -RequiredPaths @($irodoriScript) -WaitSec $cfg.WaitSec.Irodori -ConnectTimeoutMs $cfg.ConnectTimeoutMs -DryRun:$DryRun `
        -StartAction { Start-ServiceWindow -WindowTitle "aibyss-irodori-$Mode" -ScriptPath $irodoriScript })
} else {
    Write-Host "[irodori-TTS] スキップ (-Irodori 未指定)" -ForegroundColor Gray
}

# ─── 3. C2 (別ウィンドウ) ─────────────────────────────────────

Write-Host "[3/4] C2 ($Mode, port $C2Port) を別ウィンドウで起動..." -ForegroundColor Yellow
$c2ScriptPath = Join-Path $cfg.C2Dir "scripts\$RunScript"
# WHY: 設定の誤りは動いているプロセスとの照合では見つからず、窓の中では run スクリプトが拒否するだけなので、先に止める。
$c2KeyProblem = Get-ServiceStreamKeyProblem -ServiceDir $cfg.C2Dir -Mode $Mode
if ($c2KeyProblem) {
    Add-Failure -List $failures -Name "C2" -Reason $c2KeyProblem.Reason -Detail $c2KeyProblem.Detail
    $c2Step = [pscustomobject]@{ Outcome = "failed"; Health = $null }
} else {
    $c2Step = Invoke-HttpServiceStep -Name "C2" -Port $C2Port -Failures $failures -ExpectedStream (Get-ServiceStreamKey -ServiceDir $cfg.C2Dir -Mode $Mode) -ScriptLabel ([System.IO.Path]::GetRelativePath($cfg.RepoRoot, $c2ScriptPath)) `
        -RequiredPaths @($c2ScriptPath, (Join-Path $cfg.C2Dir $ModeEnvFile)) -WaitSec $cfg.WaitSec.C2 -ConnectTimeoutMs $cfg.ConnectTimeoutMs -DryRun:$DryRun `
        -StartAction { Start-ServiceWindow -WindowTitle "aibyss-c2-$Mode" -ScriptPath $c2ScriptPath }
}
if ($c2Step.Outcome -in @("running", "started")) {
    $RunningPorts.Add($C2Port)
}

# ─── 4. V2 (別ウィンドウ) ─────────────────────────────────────

Write-Host "[4/4] V2 ($Mode, port $V2Port) を別ウィンドウで起動..." -ForegroundColor Yellow
$v2ScriptPath = Join-Path $cfg.V2Dir "scripts\$RunScript"
$v2KeyProblem = Get-ServiceStreamKeyProblem -ServiceDir $cfg.V2Dir -Mode $Mode
if ($V2Endpoint.HostProblem) {
    # WHY: 接続で確かめられないアドレスのまま窓を開くと、動いていても上限まで待って赤くなり、原因が読めない。
    Add-Failure -List $failures -Name "V2" -Reason $V2Endpoint.HostProblem
}
if ($v2KeyProblem) {
    Add-Failure -List $failures -Name "V2" -Reason $v2KeyProblem.Reason -Detail $v2KeyProblem.Detail
}
if ($V2Endpoint.HostProblem -or $v2KeyProblem) {
    $v2Step = [pscustomobject]@{ Outcome = "failed"; Health = $null }
} else {
    $v2Step = Invoke-HttpServiceStep -Name "V2" -Port $V2Port -Address $V2Address -Failures $failures -ExpectedStream (Get-ServiceStreamKey -ServiceDir $cfg.V2Dir -Mode $Mode) -ScriptLabel ([System.IO.Path]::GetRelativePath($cfg.RepoRoot, $v2ScriptPath)) `
        -RequiredPaths @($v2ScriptPath, (Join-Path $cfg.V2Dir $ModeEnvFile)) -WaitSec $cfg.WaitSec.V2 -ConnectTimeoutMs $cfg.ConnectTimeoutMs -DryRun:$DryRun `
        -StartAction { Start-ServiceWindow -WindowTitle "aibyss-v2-$Mode" -ScriptPath $v2ScriptPath }
}

# WHY: OBS の PC が繋がっていないことは他のどの点検でも見えない。OBS を後から開くこともあるので
#      失敗にはせず、起動の時点で気づけるように黄色で出す。
if ($V2Endpoint.IsLan -and $v2Step.Health) {
    $wsClients = Get-WsClientCount -Health $v2Step.Health
    if ($wsClients -and $wsClients.Lan -eq 0) {
        Write-Host "  V2 へ LAN からの接続がまだありません。OBS を別の PC で動かしているなら README の確認手順を見てください" -ForegroundColor Yellow
    }
}

# ─── 5. loopback の確認 ───────────────────────────────────────

Write-Host "[確認] 認証のないサービスが LAN へ出ていないか..." -ForegroundColor Yellow
# WHY: ポートは設定で変えられるので同じ値が重なることがある。ハッシュのリテラルは重なると例外になるので、1 つずつ入れる。
$GuardedPorts = @{}
$GuardedPorts[$cfg.Ports.Redis] = "Redis"
$GuardedPorts[$cfg.Ports.Voicevox] = "VOICEVOX"
# WHY: 使わないモードの C2 のポートは読めないまま $null で届くことがある（$null はハッシュのキーにできない）。
#      どのポートを確かめればよいか分からないので、確かめていないことを黄色で言う。
foreach ($c2Guard in @(@{ Key = "C2Dev"; Name = "C2 (dev)" }, @{ Key = "C2Prod"; Name = "C2 (prod)" })) {
    $c2GuardPort = $cfg.Ports[$c2Guard.Key]
    if ($null -eq $c2GuardPort) {
        Write-Host "  $($c2Guard.Name): ポートを読めないので、LAN へ出ていないかの確認を省きました" -ForegroundColor Yellow
        continue
    }
    $GuardedPorts[$c2GuardPort] = $c2Guard.Name
}
# WHY: V2_HUD_HOST に LAN のアドレスを書くのは、LAN へ出すと決めたとき。そのときは Firewall で相手を絞る運用で、
#      ここでは失敗にしない。それ以外で LAN から繋がるのは、意図しない露出なので失敗にする。
if ($V2Endpoint.IsLan) {
    Write-Host "  V2_HUD_HOST で LAN へ出す指定なので、port $V2Port は確認から外します" -ForegroundColor Gray
} else {
    $GuardedPorts[$V2Port] = "V2"
    if ($v2Step.Outcome -in @("running", "started")) {
        $RunningPorts.Add($V2Port)
    }
}
Invoke-ExposureCheck -Config $cfg -Failures $failures -GuardedPorts $GuardedPorts -RunningPorts $RunningPorts.ToArray() -DockerPorts @($cfg.Ports.Redis, $cfg.Ports.Voicevox)

# ─── 完了 ────────────────────────────────────────────────────

if ($failures.Count -gt 0) {
    Exit-WithFailureReport
}

if ($DryRun) {
    Write-Host ""
    Write-Host "判定: 問題なし (dry-run のため何も起動していません)" -ForegroundColor Green
    Write-Host ""
    exit 0
}

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " 起動完了 ($Mode モード)" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
Write-Host "サービス:"
Write-Host "  Redis        : 127.0.0.1:$($cfg.Ports.Redis)"
if (-not $NoVoicevox) {
    Write-Host "  VOICEVOX     : http://127.0.0.1:$($cfg.Ports.Voicevox)"
}
if ($Irodori) {
    Write-Host "  irodori-TTS  : http://127.0.0.1:$($cfg.Ports.Irodori)"
}
Write-Host "  C2 ($Mode)    : http://127.0.0.1:$C2Port"
Write-Host "  V2 HUD       : http://${V2Address}:$V2Port"
Write-Host ""
Write-Host "次のステップ - L2 (run_loop) を起動:" -ForegroundColor Yellow
Write-Host "  dev  : $(Join-Path $cfg.L2Dir 'scripts\l2-start-dev.bat')"
Write-Host "  prod : $(Join-Path $cfg.L2Dir 'scripts\l2-start-prod.bat')"
Write-Host ""
Write-Host "停止: .\aibyss.ps1 stop"
Write-Host "状態: .\aibyss.ps1 status"
Write-Host ""
exit 0
