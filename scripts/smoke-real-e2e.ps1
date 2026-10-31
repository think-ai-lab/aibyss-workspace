<#
.SYNOPSIS
    A.I.byss Suite — real E2E スモークテスト

.DESCRIPTION
    Redis / C2 / V2 が起動済みの状態で
    L2 エミッタ (audio-file path) を実行し、
    C2 タイムラインで 3〜4 イベントを確認する。

    【前提】
    - Redis     : aibyss-workspace で docker compose up -d 済み
    - C2        : http://127.0.0.1:8100 で起動済み
    - V2        : http://127.0.0.1:3200 で起動済み（任意。起動なしでも total=3）
    - VOICEVOX  : http://127.0.0.1:15021 で起動済み（real TTS の場合のみ）

    【環境変数（.env ではなく PowerShell セッションで設定しておく場合）】
    $env:OPENAI_API_KEY = "sk-..."       # real STT / LLM 使用時
    $env:L2_USE_REAL_LLM = "true"        # real LLM を使う場合
    $env:L2_USE_REAL_STT = "true"        # real STT を使う場合
    $env:L2_USE_REAL_TTS = "true"        # real TTS (VOICEVOX) を使う場合

    環境変数が未設定の場合はダミーモードで動作する（API キー不要）。

.PARAMETER Mode
    "dummy"  : ダミーモード（real API 不使用。デフォルト）
    "real"   : real STT + real LLM + real TTS（OPENAI_API_KEY + VOICEVOX 必須）

.PARAMETER L2Dir
    aibyss-lab-lounge リポジトリのパス（デフォルト: ../aibyss-lab-lounge）

.PARAMETER C2Url
    C2 API ベース URL（デフォルト: http://127.0.0.1:8100）

.EXAMPLE
    # ダミーモード（API キー不要）
    .\scripts\smoke-real-e2e.ps1

    # real モード
    .\scripts\smoke-real-e2e.ps1 -Mode real

.NOTES
    詳細は docs/plan/real-e2e.md を参照。
#>

param(
    [ValidateSet("dummy", "real")]
    [string]$Mode = "dummy",

    [string]$L2Dir = (Join-Path $PSScriptRoot "..\..\aibyss-lab-lounge"),

    [string]$C2Url = "http://127.0.0.1:8100"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ─── カラー出力ヘルパー ──────────────────────────────────────────

function Write-Ok($msg)   { Write-Host "[OK]   $msg" -ForegroundColor Green }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }

# ─── 前提チェック ────────────────────────────────────────────────

Write-Info "=== A.I.byss real E2E スモークテスト (mode=$Mode) ==="
Write-Info ""

# L2 ディレクトリ存在確認
$L2Dir = Resolve-Path $L2Dir -ErrorAction SilentlyContinue
if (-not $L2Dir) {
    Write-Fail "aibyss-lab-lounge が見つかりません。-L2Dir を指定してください。"
    exit 1
}
Write-Ok "L2 dir: $L2Dir"

# C2 疎通確認
try {
    $null = Invoke-RestMethod "$C2Url/docs" -TimeoutSec 3 -ErrorAction Stop
    Write-Ok "C2 が起動しています: $C2Url"
} catch {
    Write-Fail "C2 に接続できません ($C2Url)。先に C2 を起動してください:"
    Write-Host "  cd aibyss-coral-chronicle"
    Write-Host "  uv run uvicorn coral_chronicle.main:app --host 127.0.0.1 --port 8100"
    exit 1
}

# V2 疎通確認（任意）
$v2Running = $false
try {
    $null = Invoke-WebRequest "http://127.0.0.1:3200" -TimeoutSec 2 -ErrorAction Stop
    $v2Running = $true
    Write-Ok "V2 HUD が起動しています: http://127.0.0.1:3200"
} catch {
    Write-Warn "V2 HUD に接続できません。V2 なしで続行します（total=3 になります）。"
}

# ─── audio-file (サンプル WAV) の準備 ──────────────────────────

$SamplesDir = Join-Path $L2Dir "samples"
$SampleWav  = Join-Path $SamplesDir "smoke_test.wav"

if (-not (Test-Path $SampleWav)) {
    Write-Info "サンプル WAV を生成します: $SampleWav"
    New-Item -ItemType Directory -Force -Path $SamplesDir | Out-Null

    # Python stdlib のみで 1 秒 / 440 Hz の WAV を生成
    $genScript = @"
import wave, struct, math, pathlib
p = pathlib.Path(r'$SampleWav')
p.parent.mkdir(parents=True, exist_ok=True)
with wave.open(str(p), 'w') as wf:
    wf.setnchannels(1); wf.setsampwidth(2); wf.setframerate(16000)
    frames = [struct.pack('<h', int(32767 * math.sin(2*math.pi*440*t/16000)))
              for t in range(16000)]
    wf.writeframes(b''.join(frames))
print('generated:', p)
"@
    Push-Location $L2Dir
    python -c $genScript
    Pop-Location
    Write-Ok "サンプル WAV を生成しました: $SampleWav"
} else {
    Write-Ok "サンプル WAV が存在します: $SampleWav"
}

# ─── 環境変数の確認（real モード） ──────────────────────────────

if ($Mode -eq "real") {
    if (-not $env:OPENAI_API_KEY) {
        Write-Fail "OPENAI_API_KEY が未設定です。.env または PowerShell セッションで設定してください。"
        exit 1
    }
    $env:L2_USE_REAL_STT = "true"
    $env:L2_USE_REAL_LLM = "true"
    $env:L2_USE_REAL_TTS = "true"
    if (-not $env:L2_TTS_PROVIDER) { $env:L2_TTS_PROVIDER = "voicevox" }
    if (-not $env:L2_TTS_VOICE)    { $env:L2_TTS_VOICE = "89" }
    if (-not $env:L2_TTS_SPEAKER)  { $env:L2_TTS_SPEAKER = "Voidoll" }
    if (-not $env:L2_TTS_OUTPUT_DIR) { $env:L2_TTS_OUTPUT_DIR = "./data/audio" }
    Write-Info "real モード: L2_USE_REAL_STT/LLM/TTS=true"
} else {
    # ダミーモード: .env に real 設定が残っていても上書きして確実にダミーで動かす
    $env:L2_USE_REAL_LLM = "false"
    $env:L2_USE_REAL_STT = "false"
    $env:L2_USE_REAL_TTS = "false"
    Write-Info "ダミーモード: API キー不要 (L2_USE_REAL_LLM/STT/TTS=false)"
}

# ─── L2 エミッタを実行 ───────────────────────────────────────────

$SID = "smoke-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
Write-Info ""
Write-Info "=== L2 エミッタ実行 (stream_id=$SID) ==="

Push-Location $L2Dir
try {
    if ($Mode -eq "real") {
        uv run python -m lab_lounge.emitter --audio-file $SampleWav --stream-id $SID
    } else {
        uv run python -m lab_lounge.emitter "スモークテスト発話" --stream-id $SID
    }
} catch {
    Write-Fail "L2 エミッタの実行に失敗しました: $_"
    Pop-Location
    exit 1
}
Pop-Location

# ─── C2 タイムライン確認 ─────────────────────────────────────────

Write-Info ""
Write-Info "=== C2 タイムライン確認 (stream_id=$SID) ==="

# V2 が処理する時間を少し待つ
Start-Sleep -Seconds 2

try {
    $timeline = Invoke-RestMethod "$C2Url/timeline?stream_id=$SID" -ErrorAction Stop
} catch {
    Write-Fail "C2 タイムライン取得に失敗しました: $_"
    exit 1
}

$total     = $timeline.total
$events    = $timeline.events
$types     = $events | Select-Object -ExpandProperty type

Write-Info "取得イベント数: $total"
$types | ForEach-Object { Write-Info "  - $_" }

# 期待するタイプ
$expectedCore = @("utterance.final", "llm.final", "tts.done")
$allPass = $true

foreach ($t in $expectedCore) {
    if ($types -contains $t) {
        Write-Ok "$t が保存されています"
    } else {
        Write-Fail "$t が見つかりません"
        $allPass = $false
    }
}

if ($v2Running) {
    if ($types -contains "hud.caption") {
        Write-Ok "hud.caption が保存されています"
    } else {
        Write-Warn "hud.caption が見つかりません（V2 の処理が遅れている可能性）"
        Write-Warn "  少し待ってから再確認: Invoke-RestMethod '$C2Url/timeline?stream_id=$SID'"
    }
}

# stream_idx 連番チェック
$indices = $events | Select-Object -ExpandProperty stream_idx | Sort-Object
for ($i = 0; $i -lt $indices.Count; $i++) {
    if ($indices[$i] -ne $i) {
        Write-Warn "stream_idx に欠番があります: $($indices -join ', ')"
        break
    }
}
if ($indices.Count -gt 0) {
    Write-Ok "stream_idx が連番です: $(($indices | Sort-Object) -join ', ')"
}

# ─── LangSmith ヒント ────────────────────────────────────────────

Write-Info ""
if ($env:LANGSMITH_TRACING -eq "true") {
    Write-Ok "LangSmith tracing が有効です。確認 URL:"
    Write-Host "  https://smith.langchain.com -> project '$($env:LANGSMITH_PROJECT ?? 'aibyss-lab-lounge')'"
    Write-Host "  filter: aibyss.stream_id = $SID"
} else {
    Write-Info "LangSmith tracing は無効です（LANGSMITH_TRACING=false）。"
    Write-Info "有効化するには .env に LANGSMITH_TRACING=true + LANGSMITH_API_KEY を設定してください。"
}

# ─── V2 HUD ヒント ────────────────────────────────────────────────

Write-Info ""
if ($v2Running) {
    Write-Info "HUD 確認: ブラウザで http://127.0.0.1:3200 を開いてください。"
    Write-Info "字幕エリアに LLM 応答テキストが表示されれば成功です。"
}

# ─── 最終結果 ─────────────────────────────────────────────────────

Write-Info ""
Write-Info "=== 結果 ==="
if ($allPass) {
    Write-Ok "PASS — 3 コアイベント (utterance.final / llm.final / tts.done) が C2 に保存されました"
    Write-Ok "stream_id: $SID"
} else {
    Write-Fail "FAIL — 一部のイベントが見つかりません。ログを確認してください。"
    exit 1
}
