# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — 観測スクリプトラッパー
# ──────────────────────────────────────────────────────────────
# observe.py を L2 の uv 環境で実行する。
# L2 の obs extra (langsmith / python-dotenv / httpx) を借りる。
#
# 通常は aibyss.ps1 から `aibyss observe dev` で呼び出される。
#
# 使い方:
#   .\observe.ps1                          # dev モード, 直近 30 分
#   .\observe.ps1 -Mode prod -Since 2h     # prod モード, 直近 2 時間
#   .\observe.ps1 -Output reports\my.md    # 出力先指定
#
# 終了コード: observe.py の終了コードをそのまま返す（1 = LangSmith の記録を取れなかった）。
# ──────────────────────────────────────────────────────────────

param(
    [ValidateSet("dev", "prod")]
    [string]$Mode = "dev",

    [string]$Since = "30m",

    [string]$Output = "",

    [string]$Project = ""
)

$ErrorActionPreference = "Stop"

$WsDir = Split-Path -Parent $PSScriptRoot
$RepoRoot = Split-Path -Parent $WsDir
$L2Dir = Join-Path $RepoRoot "aibyss-lab-lounge"
$ObservePy = Join-Path $PSScriptRoot "observe.py"

if (-not (Test-Path $L2Dir)) {
    Write-Error "L2 dir が見つかりません: $L2Dir"
    exit 1
}
if (-not (Test-Path $ObservePy)) {
    Write-Error "observe.py が見つかりません: $ObservePy"
    exit 1
}

# Python に渡す引数を組み立てる
$pyArgs = @("--mode", $Mode, "--since", $Since)
if ($Output)  { $pyArgs += @("--output", $Output) }
if ($Project) { $pyArgs += @("--project", $Project) }

Write-Host "[observe] L2 uv 環境で observe.py を実行..." -ForegroundColor Cyan
Write-Host "  mode=$Mode since=$Since" -ForegroundColor Gray
Write-Host ""

Push-Location $L2Dir
try {
    uv run --extra obs python $ObservePy @pyArgs
    $exitCode = $LASTEXITCODE
} finally {
    Pop-Location
}
# WHY: これがないと observe.py が失敗してもこのスクリプトは exit 0 で終わり、呼び出し元から失敗が見えない。
exit $exitCode
