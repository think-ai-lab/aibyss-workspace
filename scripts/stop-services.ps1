# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス一括停止
# ──────────────────────────────────────────────────────────────
# C2 / V2 / VOICEVOX を停止する。Redis は明示指定 (-StopRedis) しない限り残す。
# (Redis の頻繁な再起動は AOF への影響があり、また他作業で使い回す前提のため)
#
# 停止戦略:
#   - C2/V2: ポート番号で identify → OwningProcess を Stop-Process
#   - VOICEVOX: docker stop aibyss-voicevox
#   - 親 PowerShell ウィンドウ (タイトル aibyss-*) は自動で終了するはずだが、
#     残っていればタイトルマッチで stop する
# ──────────────────────────────────────────────────────────────

param(
    [switch]$StopRedis
)

$ErrorActionPreference = "Continue"

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 停止" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

function Stop-PortListener {
    <#
    .SYNOPSIS
        指定ポートで listening しているプロセスを停止する。
    #>
    param(
        [int]$Port,
        [string]$Label
    )
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -First 1
    if (-not $conn) {
        Write-Host "  $Label (port $Port): 停止済み" -ForegroundColor Gray
        return
    }
    $procId = $conn.OwningProcess
    try {
        $proc = Get-Process -Id $procId -ErrorAction Stop
        $procName = $proc.ProcessName
    } catch {
        $procName = "(unknown)"
    }
    try {
        Stop-Process -Id $procId -Force -ErrorAction Stop
        Write-Host "  $Label (port $Port, $procName PID=$procId): 停止" -ForegroundColor Green
    } catch {
        Write-Warning "  $Label (port $Port, PID=$procId): 停止失敗 — $_"
    }
}

# ─── C2 (prod / dev 両方) ─────────────────────────────────────

Write-Host "[1/4] C2..." -ForegroundColor Yellow
Stop-PortListener -Port 8100 -Label "C2 (prod)"
Stop-PortListener -Port 8101 -Label "C2 (dev)"

# ─── V2 ───────────────────────────────────────────────────────

Write-Host "[2/4] V2 HUD..." -ForegroundColor Yellow
Stop-PortListener -Port 3200 -Label "V2 HUD"

# ─── irodori-TTS サイドカー (opt-in 起動分。未起動なら no-op) ──────
Write-Host "[irodori-TTS] サイドカー..." -ForegroundColor Yellow
Stop-PortListener -Port 18080 -Label "irodori-TTS"

# ─── VOICEVOX (docker container) ──────────────────────────────

Write-Host "[3/4] VOICEVOX..." -ForegroundColor Yellow
$vvRunning = docker ps --filter "name=^aibyss-voicevox$" --format "{{.Names}}" 2>$null
if ($vvRunning -eq "aibyss-voicevox") {
    docker stop aibyss-voicevox 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
    Write-Host "  VOICEVOX (docker): 停止" -ForegroundColor Green
} else {
    Write-Host "  VOICEVOX (docker): 停止済み or 未起動" -ForegroundColor Gray
}

# ─── 残った PowerShell ウィンドウ (aibyss-*) を片付け ────────

# C2/V2 内部の uvicorn/tsx を kill しても、それを起動した親 PowerShell は
# プロンプトに戻って残ることがある。タイトルマッチで明示的に閉じる。
$ghostWindows = Get-Process -ErrorAction SilentlyContinue |
    Where-Object { $_.MainWindowTitle -match "^aibyss-(c2|v2|irodori)-" }
foreach ($proc in $ghostWindows) {
    try {
        Stop-Process -Id $proc.Id -Force -ErrorAction Stop
        Write-Host "  PowerShell ウィンドウ '$($proc.MainWindowTitle)' を閉じる" -ForegroundColor Green
    } catch {
        # 既に閉じている場合は無視
    }
}

# ─── Redis ────────────────────────────────────────────────────

Write-Host "[4/4] Redis..." -ForegroundColor Yellow
if ($StopRedis) {
    $WsDir = Split-Path -Parent $PSScriptRoot
    Push-Location $WsDir
    try {
        docker compose stop redis 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
        Write-Host "  Redis: 停止" -ForegroundColor Green
    } finally {
        Pop-Location
    }
} else {
    Write-Host "  Redis: 稼働継続 (停止するには -StopRedis を指定)" -ForegroundColor Gray
}

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " 停止完了" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""
