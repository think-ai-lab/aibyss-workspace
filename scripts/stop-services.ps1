#Requires -Version 7.5
# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス一括停止
# ──────────────────────────────────────────────────────────────
# C2 / V2 / irodori-TTS / VOICEVOX を停止する。Redis は明示指定 (-StopRedis) しない限り残す。
# (Redis の頻繁な再起動は AOF への影響があり、また他作業で使い回す前提のため)
# L2 (run_loop) は止めない。対話的に別の窓で動かすものなので、動いていれば黄色で知らせる。
#
# 止まったかどうかは TCP 接続で確かめ、成否を終了コードと赤い一覧で返す
# （0 = 全部止まった / 1 = 失敗あり / 2 = 差し替えの JSON が足りないので何もしていない）。
#
# 停止戦略:
#   - C2/V2/irodori: ポートへ接続できれば持ち主を探し、Suite のサービスだとコマンドラインで確かめてから Stop-Process し、
#     閉じるまで接続で確かめる。別のプログラムなら止めずに赤い一覧へ積む
#   - 設定の外で動いていたサービス: ポートの処理の後で残りをコマンドラインで探し、親が後を追って終わるのを待ってから
#     止める (ポートやアドレスの設定を書き換える前に起動したものなど)
#   - VOICEVOX: docker stop aibyss-voicevox
#   - 親 PowerShell ウィンドウ (タイトル aibyss-*) は自動で終了するはずだが、
#     残っていればタイトルマッチで stop する (PowerShell のプロセスだけ。Windows Terminal のタブはプロンプトで残る。
#     stop を流している窓は閉じない)
# ──────────────────────────────────────────────────────────────

param(
    [switch]$StopRedis,
    # テスト用: ポートや配置、窓のタイトルとプロセスのパターンを差し替える JSON（lib/config.ps1 の Get-SuiteConfig を参照）。
    [string]$OverridesPath = ""
)

$ErrorActionPreference = "Continue"
Set-StrictMode -Version Latest

foreach ($lib in @("native", "net", "failures", "docker", "config", "stop")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

$cfg = Get-SuiteConfig -ScriptsDir $PSScriptRoot -OverridesPath $OverridesPath

# WHY: 差し替えの足りないまま流すと、テストが動いている実サービスや実の窓を止めてしまう。何かをする前に終わる。
if ($OverridesPath) {
    $missingOverrides = @(Get-MissingStopOverride -Config $cfg)
    if ($missingOverrides.Count -gt 0) {
        Write-Host "差し替えの JSON に足りない項目があるので、何もせずに終わります: $($missingOverrides -join ', ')" -ForegroundColor Red
        exit 2
    }
}

$failures = New-FailureList

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 停止" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

function Find-PortOwner {
    <#
    .SYNOPSIS
        指定のポートで待ち受けているプロセスの PID を返す。

    .DESCRIPTION
        生死の判定には使わない。誰を止めるかを探すためだけに読む。
        WHY: -State Listen では探さない。この条件だと listener を返さない環境がある（State が空のまま返り、
        条件に一致しない）。行の選び方は lib/stop.ps1 の Select-PortOwnerId を参照。

    .PARAMETER Port
        ポート。

    .PARAMETER Address
        接続で確かめたアドレス。

    .OUTPUTS
        PID の配列（見つからなければ空）
    #>
    param([Parameter(Mandatory)][int]$Port, [string]$Address = "")

    return @(Select-PortOwnerId -Rows @(Get-NetTCPConnection -LocalPort $Port -ErrorAction SilentlyContinue) -Address $Address)
}

$stopProcess = { param($ProcessId) Stop-Process -Id $ProcessId -Force -ErrorAction Stop }
$listProcesses = { Get-CimInstance Win32_Process -ErrorAction Stop }

# stop を流している自分と親は止めない。一覧が読めなければ自分だけになる（親のシェルを止めても、自分は最後まで流れる）。
$selfAndParents = @(Get-SelfAndAncestorProcessId -Processes @(try { & $listProcesses } catch { $null = $_ }) -ProcessId $PID)

$stopArguments = @{
    Failures         = $failures
    ConnectTimeoutMs = $cfg.ConnectTimeoutMs
    FindOwner        = { param($Port, $Address) Find-PortOwner -Port $Port -Address $Address }
    IsSuiteOwner     = {
        param($ProcessId)
        $owner = Get-CimInstance Win32_Process -Filter "ProcessId = $ProcessId" -ErrorAction Stop
        return (Test-SuiteServiceProcess -Name $owner.Name -CommandLine $owner.CommandLine -Pattern $cfg.ServiceProcessPattern -Names $cfg.ServiceProcessNames)
    }
    StopProcess      = $stopProcess
}

# ─── 設定の問題 ───────────────────────────────────────────────

# WHY: 読めないポートを既定へ読み替えると、そのポートの別のサービスを取り違えて止めてしまう。接続も試さない。
foreach ($problem in $cfg.PortProblems) {
    Add-Failure -List $failures -Name $problem.Service -Reason $problem.Reason -Detail @("直してから流し直してください。このポートのサービスは確かめていません")
}
$v2HostProblems = @(@("dev", "prod") | ForEach-Object { (Get-V2Endpoint -Config $cfg -Mode $_).HostProblem } | Where-Object { $_ } | Select-Object -Unique)
foreach ($problem in $v2HostProblems) {
    Add-Failure -List $failures -Name "V2" -Reason $problem -Detail @("直してから流し直してください。このアドレスの V2 は確かめていません")
}

# ─── C2 (prod / dev 両方) ─────────────────────────────────────

Write-Host "[1/4] C2..." -ForegroundColor Yellow
foreach ($c2 in @(@{ Label = "C2 (prod)"; Port = $cfg.Ports.C2Prod }, @{ Label = "C2 (dev)"; Port = $cfg.Ports.C2Dev })) {
    if ($null -ne $c2.Port) {
        [void](Stop-ListeningService -Label $c2.Label -Port $c2.Port @stopArguments)
    }
}

# ─── V2 ───────────────────────────────────────────────────────

# WHY: どちらのモードで動いているかは分からないので、両方の設定の接続先を確かめる。
Write-Host "[2/4] V2 HUD..." -ForegroundColor Yellow
foreach ($endpoint in @(Get-V2EndpointCandidate -Config $cfg)) {
    [void](Stop-ListeningService -Label "V2 HUD" -Address $endpoint.Address -Port $endpoint.Port @stopArguments)
}

# ─── irodori-TTS サイドカー (opt-in 起動分。未起動なら no-op) ──────
Write-Host "[irodori-TTS] サイドカー..." -ForegroundColor Yellow
[void](Stop-ListeningService -Label "irodori-TTS" -Port $cfg.Ports.Irodori @stopArguments)

# ─── 設定の外で動いているサービス ─────────────────────────────

Write-Host "[確認] 設定の外で動いているサービス..." -ForegroundColor Yellow
[void](Stop-LeftoverServiceProcess -Pattern $cfg.ServiceProcessPattern -Names $cfg.ServiceProcessNames -Failures $failures -ListProcesses $listProcesses -StopProcess $stopProcess -ExcludeIds $selfAndParents)

# ─── VOICEVOX (docker container) ──────────────────────────────

$dockerState = Test-DockerDaemon
Write-Host "[3/4] VOICEVOX..." -ForegroundColor Yellow
Invoke-VoicevoxStop -Config $cfg -Failures $failures -DockerState $dockerState

# ─── 残った PowerShell ウィンドウ (aibyss-*) を片付け ────────

# C2/V2 内部の uvicorn/tsx を kill しても、それを起動した親 PowerShell は
# プロンプトに戻って残ることがある。タイトルマッチで明示的に閉じる。
Close-ServiceWindow -Processes @(Get-Process -ErrorAction SilentlyContinue) -TitlePattern $cfg.WindowTitlePattern -StopProcess $stopProcess -ExcludeIds $selfAndParents

# ─── Redis ────────────────────────────────────────────────────

Write-Host "[4/4] Redis..." -ForegroundColor Yellow
if ($StopRedis) {
    Invoke-RedisStop -Config $cfg -Failures $failures -DockerState $dockerState
} else {
    Write-Host "  Redis: 稼働継続 (停止するには -StopRedis を指定)" -ForegroundColor Gray
}

# ─── L2 ───────────────────────────────────────────────────────

# 止めずに知らせるだけ。一覧が読めないときは省く（設定の外のサービスの確認が先に赤くなっている）。
try {
    Write-L2RunLoopNotice -Processes @(& $listProcesses) -Pattern $cfg.L2ProcessPattern -Names $cfg.L2ProcessNames
} catch {
    $null = $_
}

# ─── 完了 ─────────────────────────────────────────────────────

if ($failures.Count -gt 0) {
    Write-FailureReport -List $failures -Title "停止できていません"
    exit 1
}

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " 停止完了" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
exit 0
