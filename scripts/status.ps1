# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — サービス状態確認
# ──────────────────────────────────────────────────────────────
# 各サービスの稼働状態を表形式で表示する。
# ──────────────────────────────────────────────────────────────

$ErrorActionPreference = "Continue"

function Test-PortHealth {
    param([int]$Port, [string]$HealthUrl = $null)
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
    if (-not $conn) {
        return @{ Listening = $false; Healthy = $false; Pid = $null; ProcName = $null }
    }
    $procId = ($conn | Select-Object -First 1).OwningProcess
    $procName = (Get-Process -Id $procId -ErrorAction SilentlyContinue).ProcessName
    $healthy = $true
    if ($HealthUrl) {
        try {
            Invoke-WebRequest -Uri $HealthUrl -TimeoutSec 2 -UseBasicParsing -ErrorAction Stop | Out-Null
        } catch {
            $healthy = $false
        }
    }
    return @{ Listening = $true; Healthy = $healthy; Pid = $procId; ProcName = $procName }
}

function Format-Status {
    param([hashtable]$Result, [string]$Name, [int]$Port)
    if (-not $Result.Listening) {
        Write-Host ("  {0,-18} port {1,-5} : " -f $Name, $Port) -NoNewline
        Write-Host "停止" -ForegroundColor Gray
        return
    }
    $procDesc = if ($Result.ProcName) { "$($Result.ProcName) PID=$($Result.Pid)" } else { "PID=$($Result.Pid)" }
    Write-Host ("  {0,-18} port {1,-5} : " -f $Name, $Port) -NoNewline
    if ($Result.Healthy) {
        Write-Host "起動 ($procDesc)" -ForegroundColor Green
    } else {
        Write-Host "起動 ($procDesc) ※ HTTP 応答なし" -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host " A.I.byss Suite 状態" -ForegroundColor Cyan
Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
Write-Host ""

# Redis (port 6379, HTTP なし)
Format-Status -Result (Test-PortHealth -Port 6379) -Name "Redis" -Port 6379

# VOICEVOX (port 15021, HTTP /version)
# 127.0.0.1 を使い、Windows の localhost が IPv6 (::1) に解決される問題を回避する。
# (サーバは 127.0.0.1 で listening = IPv4 only のため、IPv6 接続は失敗する)
Format-Status -Result (Test-PortHealth -Port 15021 -HealthUrl "http://127.0.0.1:15021/version") -Name "VOICEVOX" -Port 15021

# irodori-TTS サイドカー (port 18080, HTTP /health) — opt-in 起動。未起動なら「停止」表示。
Format-Status -Result (Test-PortHealth -Port 18080 -HealthUrl "http://127.0.0.1:18080/health") -Name "irodori-TTS" -Port 18080

# C2 prod (port 8100, HTTP /docs)
Format-Status -Result (Test-PortHealth -Port 8100 -HealthUrl "http://127.0.0.1:8100/docs") -Name "C2 (prod)" -Port 8100

# C2 dev (port 8101, HTTP /docs)
Format-Status -Result (Test-PortHealth -Port 8101 -HealthUrl "http://127.0.0.1:8101/docs") -Name "C2 (dev)" -Port 8101

# V2 HUD (port 3200, HTTP /)
Format-Status -Result (Test-PortHealth -Port 3200 -HealthUrl "http://127.0.0.1:3200/") -Name "V2 HUD" -Port 3200

Write-Host ""

# Docker container 状態 (おまけ)
Write-Host "Docker container:" -ForegroundColor Cyan
$dockerPs = docker ps --format "  {{.Names}}: {{.Status}}" 2>$null |
    Where-Object { $_ -match "voicevox|redis|aibyss" }
if ($dockerPs) {
    $dockerPs | ForEach-Object { Write-Host $_ -ForegroundColor Gray }
} else {
    Write-Host "  (関連 container なし)" -ForegroundColor Gray
}
Write-Host ""
