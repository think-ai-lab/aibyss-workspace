<#
.SYNOPSIS
    A.I.byss Suite — Grounded E2E スモークテスト

.DESCRIPTION
    Redis / C2 / V2 が起動済みの状態で、
    RAG on/off の両方を実行して G-E2E-1〜G-E2E-4 の完了条件を確認する。

    【完了条件】
    G-E2E-1: 既存 Real E2E v1 の受け入れ条件（R-1〜R-5）が落ちない
    G-E2E-2: L2_ENABLE_RAG=true/false で切り替えられる
    G-E2E-3: seed corpus の内容について RAG on 時に知識反映された応答が返る
             （rag_used=true / answer_mode=grounded で判定）
    G-E2E-4: retrieval の有無と所要時間が llm.final メタデータから追える

    【前提】
    - Redis     : aibyss-workspace で docker compose up -d 済み
    - C2        : http://127.0.0.1:8100 で起動済み
    - V2        : http://127.0.0.1:3200 で起動済み（任意）
    - VOICEVOX  : http://127.0.0.1:15021 で起動済み（real TTS の場合のみ）
    - index     : aibyss-lab-lounge/data/index/ に build_index.py 実行済み
    - OPENAI_API_KEY 環境変数が設定済みであること（RAG + real LLM に必要）

.PARAMETER L2Dir
    aibyss-lab-lounge リポジトリのパス（デフォルト: ../aibyss-lab-lounge）

.PARAMETER C2Url
    C2 API ベース URL（デフォルト: http://127.0.0.1:8100）

.EXAMPLE
    # ワークスペースから実行
    .\scripts\smoke-grounded-e2e.ps1

.NOTES
    詳細は docs/plan/grounded-e2e.md を参照。
#>

param(
    [string]$L2Dir  = (Join-Path $PSScriptRoot "..\..\aibyss-lab-lounge"),
    [string]$C2Url  = "http://127.0.0.1:8100"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# ─── カラー出力ヘルパー ──────────────────────────────────────────

function Write-Ok($msg)   { Write-Host "[OK]   $msg" -ForegroundColor Green }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Write-Check($msg){ Write-Host "[CHECK] $msg" -ForegroundColor Magenta }

$allPass = $true
function Fail($msg) { Write-Fail $msg; $script:allPass = $false }

# ─── 前提チェック ────────────────────────────────────────────────

Write-Info "=== A.I.byss Grounded E2E スモークテスト ==="
Write-Info ""

# L2 ディレクトリ
$L2Dir = Resolve-Path $L2Dir -ErrorAction SilentlyContinue
if (-not $L2Dir) {
    Write-Fail "aibyss-lab-lounge が見つかりません。-L2Dir を指定してください。"
    exit 1
}
Write-Ok "L2 dir: $L2Dir"

# OPENAI_API_KEY — セッションに未設定なら L2 の .env から読み込む
if (-not $env:OPENAI_API_KEY) {
    $dotenvPath = Join-Path $L2Dir ".env"
    if (Test-Path $dotenvPath) {
        Get-Content $dotenvPath | ForEach-Object {
            if ($_ -match '^\s*OPENAI_API_KEY\s*=\s*(.+)$') {
                $env:OPENAI_API_KEY = $Matches[1].Trim().Trim('"').Trim("'")
            }
        }
        if ($env:OPENAI_API_KEY) {
            Write-Ok "OPENAI_API_KEY を $dotenvPath から読み込みました"
        }
    }
}
# セッション変数がクォート付きで設定されていた場合に除去する（前回実行の残留対策）
if ($env:OPENAI_API_KEY) {
    $env:OPENAI_API_KEY = $env:OPENAI_API_KEY.Trim().Trim('"').Trim("'")
}
if (-not $env:OPENAI_API_KEY) {
    Write-Fail "OPENAI_API_KEY が未設定です。PowerShell セッションか $L2Dir\.env に設定してください。"
    exit 1
}
Write-Ok "OPENAI_API_KEY が設定されています"

# index ファイル存在確認
$IndexDir    = Join-Path $L2Dir "data\index"
$ChunksJson  = Join-Path $IndexDir "chunks.json"
$EmbeddingsNpy = Join-Path $IndexDir "embeddings.npy"

if (-not (Test-Path $ChunksJson) -or -not (Test-Path $EmbeddingsNpy)) {
    Write-Fail "index ファイルが見つかりません: $IndexDir"
    Write-Host "  先に以下を実行してください:"
    Write-Host "    cd $L2Dir"
    Write-Host "    uv run python scripts/build_index.py"
    exit 1
}
Write-Ok "index ファイルが存在します: $IndexDir"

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
    Write-Warn "V2 は起動していません。V2 なしで続行します（total=3 になります）。"
}

# ─── 環境変数セット（real LLM 固定） ────────────────────────────

$env:L2_USE_REAL_LLM = "true"
$env:L2_USE_REAL_STT = "false"   # audio-file / text path なので STT は不要
$env:L2_USE_REAL_TTS = "false"   # TTS は今回の確認対象外
$env:L2_DEBUG_ARTIFACTS = "true"
$env:L2_DEBUG_LOG_DIR   = (Join-Path $L2Dir "logs")
$env:L2_LLM_MODEL       = "gpt-5.4-mini"   # smoke テスト固定（.env の独自設定を上書き）

Write-Info ""
Write-Info "real LLM モードで実行します（STT/TTS はダミー）"

# ─── ヘルパー: タイムライン取得 ──────────────────────────────────

function Get-Timeline($streamId) {
    Start-Sleep -Seconds 5
    try {
        return Invoke-RestMethod "$C2Url/timeline?stream_id=$streamId" -ErrorAction Stop
    } catch {
        return $null
    }
}

function Invoke-Emitter($text, $streamId) {
    <#
    エミッタを実行し、終了コードを確認する。
    出力は画面に表示しつつ、失敗時はエラーメッセージを返す。
    #>
    $output = uv run python -m lab_lounge.emitter $text --stream-id $streamId 2>&1
    if ($LASTEXITCODE -ne 0) {
        Write-Warn "エミッタ出力:"
        $output | ForEach-Object { Write-Host "  $_" }
        return $false
    }
    return $true
}

function Get-LlmPayload($timeline) {
    $llmEvent = $timeline.events | Where-Object { $_.type -eq "llm.final" } | Select-Object -First 1
    if ($llmEvent) { return $llmEvent.payload }
    return $null
}

# ─── G-E2E-1 / G-E2E-2(off): RAG off でコアイベントが揃う ───────

Write-Info ""
Write-Check "G-E2E-1 / G-E2E-2(off): L2_ENABLE_RAG=false でコアイベントを確認"

$env:L2_ENABLE_RAG = "false"
$SID_off = "grounded-off-$(Get-Date -Format 'yyyyMMdd-HHmmss')"

Push-Location $L2Dir
$ok = Invoke-Emitter "Think-AI Lab.について教えてください" $SID_off
Pop-Location
if (-not $ok) {
    Fail "L2 エミッタ実行失敗 (RAG off): 上記の出力を確認してください"
}

$tl_off = Get-Timeline $SID_off
if (-not $tl_off) {
    Fail "C2 タイムライン取得失敗 (stream_id=$SID_off)"
} else {
    $types_off = $tl_off.events | Select-Object -ExpandProperty type
    foreach ($t in @("utterance.final", "llm.final", "tts.done")) {
        if ($types_off -contains $t) { Write-Ok "RAG off: $t が保存されています" }
        else { Fail "RAG off: $t が見つかりません" }
    }

    $payload_off = Get-LlmPayload $tl_off
    if ($payload_off) {
        if ($payload_off.rag_used -eq $false) {
            Write-Ok "RAG off: rag_used=false を確認"
        } else {
            Fail "RAG off: rag_used が true になっています（期待: false）"
        }
        if ($payload_off.answer_mode -eq "fallback") {
            Write-Ok "RAG off: answer_mode=fallback を確認"
        } else {
            Fail "RAG off: answer_mode=$($payload_off.answer_mode)（期待: fallback）"
        }
    } else {
        Fail "RAG off: llm.final payload が取得できません"
    }
}

# ─── G-E2E-2(on) / G-E2E-3 / G-E2E-4: RAG on で知識反映を確認 ──

Write-Info ""
Write-Check "G-E2E-2(on) / G-E2E-3 / G-E2E-4: L2_ENABLE_RAG=true で知識反映を確認"

$env:L2_ENABLE_RAG = "true"
$env:L2_KB_PATH    = $IndexDir
$env:L2_RAG_TOP_K  = "3"
$SID_on = "grounded-on-$(Get-Date -Format 'yyyyMMdd-HHmmss')"

Push-Location $L2Dir
$ok = Invoke-Emitter "Think-AI Lab.のメンバーを教えてください" $SID_on
Pop-Location
if (-not $ok) {
    Fail "L2 エミッタ実行失敗 (RAG on): 上記の出力を確認してください"
}

$tl_on = Get-Timeline $SID_on
if (-not $tl_on) {
    Fail "C2 タイムライン取得失敗 (stream_id=$SID_on)"
} else {
    $types_on = $tl_on.events | Select-Object -ExpandProperty type
    foreach ($t in @("utterance.final", "llm.final", "tts.done")) {
        if ($types_on -contains $t) { Write-Ok "RAG on: $t が保存されています" }
        else { Fail "RAG on: $t が見つかりません" }
    }

    $payload_on = Get-LlmPayload $tl_on
    if ($payload_on) {
        # G-E2E-3: 知識反映（rag_used=true / answer_mode=grounded）
        if ($payload_on.rag_used -eq $true) {
            Write-Ok "G-E2E-3: rag_used=true を確認（知識参照あり）"
        } else {
            Fail "G-E2E-3: rag_used が false です（index が正しく読まれていない可能性）"
        }
        if ($payload_on.answer_mode -eq "grounded") {
            Write-Ok "G-E2E-3: answer_mode=grounded を確認"
        } else {
            Fail "G-E2E-3: answer_mode=$($payload_on.answer_mode)（期待: grounded）"
        }

        # G-E2E-4: 観測可能性（retrieval_latency_ms / retrieved_doc_count）
        if ($null -ne $payload_on.retrieval_latency_ms -and $payload_on.retrieval_latency_ms -ge 0) {
            Write-Ok "G-E2E-4: retrieval_latency_ms=$($payload_on.retrieval_latency_ms) ms を確認"
        } else {
            Fail "G-E2E-4: retrieval_latency_ms が記録されていません"
        }
        if ($payload_on.retrieved_doc_count -gt 0) {
            Write-Ok "G-E2E-4: retrieved_doc_count=$($payload_on.retrieved_doc_count) を確認"
        } else {
            Fail "G-E2E-4: retrieved_doc_count が 0 です"
        }
        if ($payload_on.retrieved_doc_ids -and $payload_on.retrieved_doc_ids.Count -gt 0) {
            Write-Ok "G-E2E-4: retrieved_doc_ids=$($payload_on.retrieved_doc_ids -join ', ') を確認"
        } else {
            Fail "G-E2E-4: retrieved_doc_ids が空です"
        }
    } else {
        Fail "RAG on: llm.final payload が取得できません"
    }
}

# ─── debug artifacts 確認 ────────────────────────────────────────

Write-Info ""
Write-Check "debug artifacts の出力確認"

$LogDir = Join-Path $L2Dir "logs"
foreach ($f in @("stt_output.json", "retrieval.json", "llm_prompt.txt", "llm_response.txt")) {
    $p = Join-Path $LogDir $f
    if (Test-Path $p) {
        Write-Ok "logs/$f が存在します"
    } else {
        Fail "logs/$f が見つかりません"
    }
}

# retrieval.json の内容チェック
$retrievalPath = Join-Path $LogDir "retrieval.json"
if (Test-Path $retrievalPath) {
    $retrieval = Get-Content $retrievalPath -Raw | ConvertFrom-Json
    if ($retrieval.rag_enabled -eq $true -and $retrieval.results.Count -gt 0) {
        Write-Ok "retrieval.json に検索結果が記録されています（$($retrieval.results.Count) 件）"
    } else {
        Fail "retrieval.json の内容が不正です"
    }
}

# ─── LangSmith ヒント ─────────────────────────────────────────────

Write-Info ""
if ($env:LANGSMITH_TRACING -eq "true") {
    Write-Ok "LangSmith tracing が有効です。確認 URL:"
    Write-Host "  https://smith.langchain.com -> project '$($env:LANGSMITH_PROJECT ?? 'aibyss-lab-lounge')'"
    Write-Host "  filter: aibyss.stream_id = $SID_on"
    Write-Host "  確認フィールド: aibyss.rag_used / aibyss.answer_mode / aibyss.retrieval_latency_ms"
} else {
    Write-Info "LangSmith tracing は無効です（LANGSMITH_TRACING=false）。"
    Write-Info "G-E2E-4 の LangSmith 確認には .env に LANGSMITH_TRACING=true を設定してください。"
}

# ─── 最終結果 ─────────────────────────────────────────────────────

Write-Info ""
Write-Info "=== 結果 ==="
if ($allPass) {
    Write-Ok "PASS — G-E2E-1〜G-E2E-4 の完了条件をすべて満たしています"
    Write-Ok "  RAG off stream_id: $SID_off"
    Write-Ok "  RAG on  stream_id: $SID_on"
} else {
    Write-Fail "FAIL — 一部の条件を満たしていません。上記のログを確認してください。"
    exit 1
}
