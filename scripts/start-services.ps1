# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス一括起動
# ──────────────────────────────────────────────────────────────
# Redis → VOICEVOX → C2 → V2 の順で起動する。
# C2/V2 は別 PowerShell ウィンドウで起動 (ログがウィンドウごとに見える)。
# L2 (run_loop) はこのスクリプトでは起動しない (手動起動)。
#
# 通常は aibyss.ps1 から呼び出されるが直接実行も可能。
# ──────────────────────────────────────────────────────────────

param(
    [ValidateSet("dev", "prod")]
    [string]$Mode = "dev",
    [switch]$NoVoicevox,
    [switch]$Irodori
)

$ErrorActionPreference = "Stop"

# ── パス解決 ──
$WsDir = Split-Path -Parent $PSScriptRoot                          # aibyss-workspace
$RepoRoot = Split-Path -Parent $WsDir                              # T:/repos/aibyss
$C2Dir = Join-Path $RepoRoot "aibyss-coral-chronicle"
$V2Dir = Join-Path $RepoRoot "aibyss-nautilus-v2"
$L2Dir = Join-Path $RepoRoot "aibyss-lab-lounge"

# ── モード別の期待ポート / スクリプト名 ──
$RunScript = if ($Mode -eq "dev") { "run_dev.ps1" } else { "run_prod.ps1" }
$C2Port    = if ($Mode -eq "dev") { 8101 } else { 8100 }
$V2Port    = 3200  # V2 は dev/prod 共通 (port は env で変えられるが既定値)

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 起動 ($Mode モード)" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

# ─── 共通ヘルパー ─────────────────────────────────────────────

function Wait-HttpReady {
    <#
    .SYNOPSIS
        指定 URL に GET リクエストが通るまで待機する。
    #>
    param(
        [string]$Url,
        [int]$TimeoutSec = 30,
        [string]$ServiceName = "service"
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        try {
            Invoke-WebRequest -Uri $Url -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop | Out-Null
            return $true
        } catch {
            Start-Sleep -Milliseconds 500
        }
    }
    Write-Warning "  $ServiceName が $TimeoutSec 秒以内に起動確認できませんでした ($Url)"
    return $false
}

function Test-PortListening {
    <#
    .SYNOPSIS
        指定ポートで listening しているプロセスがあるか確認する。
    #>
    param([int]$Port)
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    return [bool]$conn
}

function Wait-PortListening {
    <#
    .SYNOPSIS
        指定ポートが listening 状態になるまで待機する。
    .DESCRIPTION
        uvicorn / tsx は startup 完了後に listening を始めるため、port listening を
        起動完了の代理指標として使う。Invoke-WebRequest に頼らないので Windows の
        IPv4/IPv6 解決問題 (localhost が ::1 に解決されサーバは IPv4 だけで listen) を
        回避できる。
    #>
    param(
        [int]$Port,
        [int]$TimeoutSec = 60,
        [string]$ServiceName = "service"
    )
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (Test-PortListening -Port $Port) {
            return $true
        }
        Start-Sleep -Milliseconds 500
    }
    Write-Warning "  $ServiceName が $TimeoutSec 秒以内に listening になりませんでした (port $Port)"
    return $false
}

function Start-ServiceWindow {
    <#
    .SYNOPSIS
        別 PowerShell ウィンドウでサービス起動スクリプトを実行する。

    .DESCRIPTION
        PowerShell 7+ (pwsh) があれば優先利用し、無ければ Windows PowerShell 5.1 に
        フォールバックする。-ExecutionPolicy Bypass を必ず指定して、別ウィンドウ側の
        ExecutionPolicy が Restricted でも起動できるようにする。
        ※ Bypass は子プロセスに限定 (system level の policy は変更しない)。
    #>
    param(
        [string]$WindowTitle,
        [string]$ScriptPath
    )
    # pwsh が利用可能なら優先 (PSReadLine など現代的環境を確保)
    $shellExe = if (Get-Command pwsh -ErrorAction SilentlyContinue) { "pwsh.exe" } else { "powershell.exe" }
    $shellArgs = @(
        "-NoExit",
        "-ExecutionPolicy", "Bypass",
        "-Command",
        "`$Host.UI.RawUI.WindowTitle = '$WindowTitle'; & '$ScriptPath'"
    )
    Start-Process $shellExe -ArgumentList $shellArgs | Out-Null
}

# ─── 1. Redis (docker compose) ────────────────────────────────

Write-Host "[1/4] Redis (docker compose)..." -ForegroundColor Yellow
if (Test-PortListening -Port 6379) {
    Write-Host "  既に port 6379 で listening 中。スキップ。" -ForegroundColor Gray
} else {
    Push-Location $WsDir
    try {
        docker compose up -d redis 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
    } finally {
        Pop-Location
    }
    # Redis の起動確認 (port 6379 listening)
    $deadline = (Get-Date).AddSeconds(15)
    while ((Get-Date) -lt $deadline) {
        if (Test-PortListening -Port 6379) {
            Write-Host "  Redis 起動確認 (port 6379)" -ForegroundColor Green
            break
        }
        Start-Sleep -Milliseconds 500
    }
    if (-not (Test-PortListening -Port 6379)) {
        Write-Warning "  Redis が起動確認できません。docker compose ログを確認してください。"
    }
}

# ─── 2. VOICEVOX (docker) ─────────────────────────────────────

if (-not $NoVoicevox) {
    Write-Host "[2/4] VOICEVOX (docker)..." -ForegroundColor Yellow
    # WHY: 既定の 50021 は Windows の永続除外レンジ (netsh int ipv4 show excludedportrange protocol=tcp)
    #      に入り bind できないので、ホスト側を 15021 にする。コンテナ内は 50021 のまま。
    #      認証なしなので loopback だけで待ち受け、latest の変化を受けないよう版も固定する。
    if (Test-PortListening -Port 15021) {
        Write-Host "  既に port 15021 で listening 中。スキップ。" -ForegroundColor Gray
    } else {
        # 既存 container があれば再利用、無ければ新規作成
        $existing = docker ps -a --filter "name=^aibyss-voicevox$" --format "{{.Names}}" 2>$null
        if ($existing -eq "aibyss-voicevox") {
            Write-Host "  既存 container 'aibyss-voicevox' を再起動..." -ForegroundColor Gray
            docker start aibyss-voicevox 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
        } else {
            Write-Host "  container 'aibyss-voicevox' を新規作成..." -ForegroundColor Gray
            docker run -d --name aibyss-voicevox -p 127.0.0.1:15021:50021 voicevox/voicevox_engine:cpu-0.26.0 2>&1 |
                ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
        }
        # health check (127.0.0.1 を使い IPv6 解決問題を回避)
        if (Wait-HttpReady -Url "http://127.0.0.1:15021/version" -TimeoutSec 60 -ServiceName "VOICEVOX") {
            Write-Host "  VOICEVOX 起動確認 (port 15021)" -ForegroundColor Green
        }
    }
} else {
    Write-Host "[2/4] VOICEVOX: スキップ (-NoVoicevox 指定)" -ForegroundColor Gray
}

# ─── 2.5. irodori-TTS サイドカー (opt-in、別ウィンドウ) ────────────
# irodori は GPU を使う Python プロセス (docker ではない) なので、C2/V2 と同じ
# 「別ウィンドウ + ポート health check」パターンで起動する。-Irodori 指定時のみ。

if ($Irodori) {
    Write-Host "[irodori-TTS] サイドカーを別ウィンドウで起動 (opt-in)..." -ForegroundColor Yellow
    if (Test-PortListening -Port 18080) {
        Write-Host "  既に port 18080 で listening 中。スキップ。" -ForegroundColor Gray
    } else {
        $irodoriTitle = "aibyss-irodori-$Mode"
        $irodoriScript = Join-Path $L2Dir "scripts\run_irodori_sidecar.ps1"
        if (-not (Test-Path $irodoriScript)) {
            Write-Error "  irodori 起動スクリプトが見つかりません: $irodoriScript"
            exit 1
        }
        Start-ServiceWindow -WindowTitle $irodoriTitle -ScriptPath $irodoriScript
        # モデル (clone 500M + vd 600M) のロードに時間がかかるため health は長め (180s) に待つ
        if (Wait-HttpReady -Url "http://127.0.0.1:18080/health" -TimeoutSec 180 -ServiceName "irodori-TTS") {
            Write-Host "  irodori-TTS 起動確認 (port 18080)" -ForegroundColor Green
        }
    }
} else {
    Write-Host "[irodori-TTS] スキップ (-Irodori 未指定)" -ForegroundColor Gray
}

# ─── 3. C2 (別ウィンドウ) ─────────────────────────────────────

Write-Host "[3/4] C2 ($Mode, port $C2Port) を別ウィンドウで起動..." -ForegroundColor Yellow
if (Test-PortListening -Port $C2Port) {
    Write-Host "  既に port $C2Port で listening 中。スキップ。" -ForegroundColor Gray
} else {
    $c2Title = "aibyss-c2-$Mode"
    $c2ScriptPath = Join-Path $C2Dir "scripts\$RunScript"
    if (-not (Test-Path $c2ScriptPath)) {
        Write-Error "  C2 起動スクリプトが見つかりません: $c2ScriptPath"
        exit 1
    }
    # 別ウィンドウで起動: pwsh 優先 + ExecutionPolicy Bypass で安定起動
    Start-ServiceWindow -WindowTitle $c2Title -ScriptPath $c2ScriptPath
    # health check: port listening まで待機 (uvicorn の startup 完了 = listening 開始)
    # C2 は sqlite-vec / Embedding Deriver の初期化や pending event 処理で時間がかかる
    # ことがあるので 90 秒待つ
    if (Wait-PortListening -Port $C2Port -TimeoutSec 90 -ServiceName "C2") {
        Write-Host "  C2 起動確認 (port $C2Port listening)" -ForegroundColor Green
    }
}

# ─── 4. V2 (別ウィンドウ) ─────────────────────────────────────

Write-Host "[4/4] V2 ($Mode, port $V2Port) を別ウィンドウで起動..." -ForegroundColor Yellow
if (Test-PortListening -Port $V2Port) {
    Write-Host "  既に port $V2Port で listening 中。スキップ。" -ForegroundColor Gray
} else {
    $v2Title = "aibyss-v2-$Mode"
    $v2ScriptPath = Join-Path $V2Dir "scripts\$RunScript"
    if (-not (Test-Path $v2ScriptPath)) {
        Write-Error "  V2 起動スクリプトが見つかりません: $v2ScriptPath"
        exit 1
    }
    Start-ServiceWindow -WindowTitle $v2Title -ScriptPath $v2ScriptPath
    # health check: port listening まで待機 (tsx server.ts の起動 = listening 開始)
    if (Wait-PortListening -Port $V2Port -TimeoutSec 60 -ServiceName "V2 HUD") {
        Write-Host "  V2 起動確認 (port $V2Port listening)" -ForegroundColor Green
    }
}

# ─── 完了 ────────────────────────────────────────────────────

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " 起動完了 ($Mode モード)" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
Write-Host "サービス:"
Write-Host "  Redis        : 127.0.0.1:6379"
if (-not $NoVoicevox) {
    Write-Host "  VOICEVOX     : http://127.0.0.1:15021"
}
if ($Irodori) {
    Write-Host "  irodori-TTS  : http://127.0.0.1:18080"
}
Write-Host "  C2 ($Mode)    : http://127.0.0.1:$C2Port"
Write-Host "  V2 HUD       : http://127.0.0.1:$V2Port"
Write-Host ""
Write-Host "次のステップ - L2 (run_loop) を起動:" -ForegroundColor Yellow
Write-Host "  cd $L2Dir"
Write-Host "  .\scripts\$RunScript"
Write-Host ""
Write-Host "停止: .\aibyss.ps1 stop"
Write-Host "状態: .\aibyss.ps1 status"
Write-Host ""
