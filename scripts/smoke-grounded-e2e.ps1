#Requires -Version 7.5

<#
.SYNOPSIS
    A.I.byss Suite — Grounded E2E スモークテスト（今は止めています）

.DESCRIPTION
    【今は使えません】
    今の L2 は llm.final に rag_* を載せず retrieval.json も書かないので、下の完了条件は健全な環境でも満たせない。
    向き先の確認の直後で理由を出し、LLM を呼ばずに exit 1 で止まる。以降の説明は、止める処理を外したときの動きである。

    Redis / C2 / V2 が起動済みの状態で、
    RAG on/off の両方を実行して G-E2E-1〜G-E2E-4 の完了条件を確認する。
    既定の向き先は dev で、本番の正史を汚さない。

    【完了条件】
    G-E2E-1: 1 往復のイベントが揃う（utterance.final, llm.final, tts.done が各 1 件、
             V2 起動時は links に tts.done を持つ hud.caption が 1 件、stream_idx が連番）
    G-E2E-2: L2_ENABLE_RAG=true/false で切り替えられる
    G-E2E-3: seed corpus の内容について RAG on 時に知識反映された応答が返る
             （rag_used=true / answer_mode=grounded で判定）
    G-E2E-4: retrieval の有無と所要時間が llm.final メタデータから追える

    発話を流す前に、C2 と V2 の /health の stream を -StreamKey と比べる。違うか、stream がなければ
    （古いプロセス）理由を出して exit 1 で止まる。

    【前提】
    - Redis     : aibyss-workspace で docker compose up -d 済み
    - C2        : http://127.0.0.1:8101 で起動済み（/health が 200）
    - V2        : 起動済み（任意。動いていなければ hud.caption を判定しない）
    - index     : aibyss-lab-lounge/data/index/ に build_index.py 実行済み
    - OPENAI_API_KEY がセッションか L2 の .env に設定済みであること（RAG + real LLM に必要）

    【環境変数】
    環境の変更はこのスクリプトの間だけ有効で、終わると元へ戻す。
    - REDIS_STREAM_KEY  : -StreamKey の値
    - L2_OBS_WS_URL     : 空文字（実際の OBS へ接続しない）
    - LANGSMITH_TRACING : false
    - 継承した LLM の接続先 : 外す

    【debug artifacts】
    実行ごとの一時ディレクトリへ書く。PASS なら消し、FAIL なら調査用に残して場所を表示する。

.PARAMETER L2Dir
    aibyss-lab-lounge リポジトリのパス（デフォルト: ../aibyss-lab-lounge）

.PARAMETER C2Url
    C2 API ベース URL（デフォルト: dev の http://127.0.0.1:8101）

.PARAMETER StreamKey
    発行先のストリーム（デフォルト: dev の aibyss:events-dev）

.PARAMETER V2Url
    V2 のベース URL。省略すると V2 の設定（V2_HUD_HOST, V2_HUD_PORT）から決める。
    発行先が本番のストリームなら prod の設定、それ以外は dev の設定を読む。

.PARAMETER AllowProd
    本番（C2 の port 8100 か、ストリーム aibyss:events）へ向けることを許可する。
    これがないと本番へは流さず exit 2 で終わる。

.PARAMETER TimelineTimeoutSec
    タイムラインが揃うのを待つ上限（デフォルト: 15 秒）

.EXAMPLE
    # ワークスペースから実行（dev へ流す）
    .\scripts\smoke-grounded-e2e.ps1

.NOTES
    終了コード: 1 = 止めている（今は常にこれ）/ 2 = 本番への実行を拒否
    止める処理を外すと: 0 = PASS / 1 = FAIL / 2 = 本番への実行を拒否
    詳細は docs/plan/grounded-e2e.md を参照。
#>

param(
    [string]$L2Dir = (Join-Path $PSScriptRoot "..\..\aibyss-lab-lounge"),

    [string]$C2Url = "http://127.0.0.1:8101",

    [string]$StreamKey = "aibyss:events-dev",

    [string]$V2Url = "",

    [switch]$AllowProd,

    [int]$TimelineTimeoutSec = 15
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

foreach ($lib in @("health", "config", "smoke")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

# ─── カラー出力ヘルパー ──────────────────────────────────────────

function Write-Ok($msg)   { Write-Host "[OK]   $msg" -ForegroundColor Green }
function Write-Fail($msg) { Write-Host "[FAIL] $msg" -ForegroundColor Red }
function Write-Info($msg) { Write-Host "[INFO] $msg" -ForegroundColor Cyan }
function Write-Warn($msg) { Write-Host "[WARN] $msg" -ForegroundColor Yellow }
function Write-Check($msg){ Write-Host "[CHECK] $msg" -ForegroundColor Magenta }

$allPass = $true
function Fail($msg) { Write-Fail $msg; $script:allPass = $false }

# ─── ヘルパー ───────────────────────────────────────────────────

function Invoke-Emitter {
    <#
    .SYNOPSIS
        L2 エミッタを実行し、成功したかを返す。失敗時は出力を表示する。

    .PARAMETER Text
        発話テキスト。

    .PARAMETER StreamId
        今回の stream_id。

    .OUTPUTS
        bool
    #>
    param(
        [Parameter(Mandatory)][string]$Text,
        [Parameter(Mandatory)][string]$StreamId
    )

    # WHY: エミッタのログは標準エラーへ出る。Stop のままだと、ログの 1 行で失敗扱いになる版の PowerShell がある。
    $ErrorActionPreference = "Continue"
    Push-Location -LiteralPath $L2Dir
    try {
        # WHY: 素の uv run は配信前に解決器を走らせ、lock と違う依存へ入れ替えることがある。
        $output = uv run --frozen --all-extras python -m lab_lounge.emitter $Text --stream-id $StreamId 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-Warn "エミッタ出力:"
            $output | ForEach-Object { Write-Host "  $_" }
            return $false
        }
        return $true
    } finally {
        Pop-Location
    }
}

function Test-CoreTimeline {
    <#
    .SYNOPSIS
        タイムラインを取得して 1 往復の判定を行い、llm.final の payload を返す。

    .PARAMETER Label
        表示用の名前（RAG off / RAG on）。

    .PARAMETER StreamId
        読むストリーム ID。

    .OUTPUTS
        llm.final の payload。取得できなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$StreamId
    )

    $result = Wait-SmokeTimeline -C2Url $C2Url -StreamId $StreamId -V2Running $v2Running -TimeoutSec $TimelineTimeoutSec
    if (-not $result.Reachable) {
        Fail "${Label}: C2 タイムライン取得失敗 (stream_id=$StreamId)"
        return $null
    }
    if ($result.Problems.Count -gt 0) {
        $result.Problems | ForEach-Object { Fail "${Label}: $_" }
    } else {
        Write-Ok "${Label}: 1 往復のイベントが揃い、stream_idx が連番です"
    }
    $llmEvent = @($result.Events | Where-Object { $_.type -eq "llm.final" }) | Select-Object -First 1
    return (Get-JsonProperty -Object $llmEvent -Name "payload")
}

# ─── 前提チェック ────────────────────────────────────────────────

Write-Info "=== A.I.byss Grounded E2E スモークテスト ==="
Write-Info ""

# WHY: どこへも接続しないうちに止める。本番への誤爆は、最初に弾くのが一番安全。
$refusal = Get-SmokeTargetRefusal -C2Url $C2Url -StreamKey $StreamKey -AllowProd:$AllowProd
if ($refusal) {
    Write-Fail $refusal
    exit 2
}
Write-Ok "向き先: C2=$C2Url / stream=$StreamKey"

# WHY: 今の L2 は llm.final に rag_* を載せず retrieval.json も書かないので、下の判定は健全な環境でも必ず FAIL する。
#      real LLM を 2 回呼んで課金してから赤くなるので、呼ぶ前に止める。作り直すか廃止するかが決まるまでの形で、
#      本体のコードは戻せるように残してある。
#      L2 が RAG の結果を llm.final に載せるようになったら、次の 2 行を外す。
#      戻すときは、L2 が実際に出す payload を固定する回帰テストを先に足す（偽の応答だけで緑にしないため）。
Write-Fail "このスモークは今は使えません。今の L2 は llm.final に RAG の結果を載せず retrieval.json も書かないので、健全な環境でも必ず FAIL します。LLM は呼んでいません。"
exit 1

# L2 ディレクトリ
$resolvedL2 = Resolve-Path $L2Dir -ErrorAction SilentlyContinue
if (-not $resolvedL2) {
    Write-Fail "aibyss-lab-lounge が見つかりません。-L2Dir を指定してください。"
    exit 1
}
$L2Dir = $resolvedL2.Path
Write-Ok "L2 dir: $L2Dir"

# OPENAI_API_KEY — emitter の load_dotenv が .env から読むので、ここでは有無だけを確かめる
if (-not $env:OPENAI_API_KEY -and -not (Get-DotEnvValue -Path (Join-Path $L2Dir ".env") -Name "OPENAI_API_KEY")) {
    Write-Fail "OPENAI_API_KEY が未設定です。PowerShell セッションか L2 の .env に設定してください。"
    exit 1
}
Write-Ok "OPENAI_API_KEY が設定されています"

# index ファイル存在確認
$IndexDir      = Join-Path $L2Dir "data\index"
$ChunksJson    = Join-Path $IndexDir "chunks.json"
$EmbeddingsNpy = Join-Path $IndexDir "embeddings.npy"

if (-not (Test-Path $ChunksJson) -or -not (Test-Path $EmbeddingsNpy)) {
    Write-Fail "index ファイルが見つかりません: $IndexDir"
    Write-Host "  先に以下を実行してください:"
    Write-Host "    cd $L2Dir"
    Write-Host "    uv run --frozen --all-extras python scripts/build_index.py"
    exit 1
}
Write-Ok "index ファイルが存在します: $IndexDir"

# C2 疎通確認
$c2Health = Get-ServiceHealth -BaseUrl $C2Url
$c2DisabledReason = Get-SmokeC2DisabledReason -Health $c2Health
if ($c2DisabledReason) {
    Write-Fail $c2DisabledReason
    exit 1
}
if ($c2Health.State -ne "ok") {
    Write-Fail "C2 の /health が 200 ではありません (${C2Url}: $(Format-HealthDetail -Health $c2Health))。先に起動してください:"
    Write-Host "  .\scripts\aibyss.ps1 start"
    exit 1
}
$c2StreamProblem = Get-SmokeStreamProblem -Name "C2" -Health $c2Health -Url $C2Url -StreamKey $StreamKey
if ($c2StreamProblem) {
    Write-Fail $c2StreamProblem
    exit 1
}
Write-Ok "C2 の /health が 200 です: $C2Url"

# V2 疎通確認（任意）
if (-not $V2Url) {
    $v2Target = Resolve-SmokeV2Url -Config (Get-SuiteConfig -ScriptsDir $PSScriptRoot) -StreamKey $StreamKey
    if ($v2Target.Problem) {
        Write-Fail "V2 の接続先を決められません: $($v2Target.Problem)"
        exit 1
    }
    $V2Url = $v2Target.Url
}
$v2Health = Get-ServiceHealth -BaseUrl $V2Url
$v2State = Resolve-SmokeV2State -Health $v2Health
if ($v2State -eq "broken") {
    Write-Fail "V2 が listen 中ですが /health が 200 ではありません (${V2Url}: $(Format-HealthDetail -Health $v2Health))。"
    exit 1
}
if ($v2State -eq "running") {
    $v2StreamProblem = Get-SmokeStreamProblem -Name "V2" -Health $v2Health -Url $V2Url -StreamKey $StreamKey
    if ($v2StreamProblem) {
        Write-Fail $v2StreamProblem
        exit 1
    }
    Write-Ok "V2 の /health が 200 です: $V2Url"
} else {
    Write-Warn "V2 は動いていません (${V2Url}: $(Format-HealthDetail -Health $v2Health))。hud.caption は判定しません。"
}
$v2Running = $v2State -eq "running"

# ─── 環境変数セット（real LLM 固定） ────────────────────────────

$RunStamp = Get-Date -Format "yyyyMMdd-HHmmss"
# WHY: L2 の logs/ の直下だと前回の実行の成果物が残っていて、今回書かれなくても「存在する」と判定してしまう。
#      LLM のプロンプトを含むので、L2 の作業ツリーへ置いて commit に混ざる危険も避ける。
$LogDir = Join-Path ([System.IO.Path]::GetTempPath()) "aibyss-smoke-grounded-$RunStamp"

$smokeEnvironment = Get-SmokeBaseEnvironment -C2Url $C2Url -StreamKey $StreamKey
$smokeEnvironment["L2_USE_REAL_LLM"] = "true"
$smokeEnvironment["L2_USE_REAL_STT"] = "false"   # audio-file / text path なので STT は不要
$smokeEnvironment["L2_USE_REAL_TTS"] = "false"   # TTS は今回の確認対象外
$smokeEnvironment["L2_DEBUG_ARTIFACTS"] = "true"
$smokeEnvironment["L2_DEBUG_LOG_DIR"] = $LogDir
$smokeEnvironment["L2_LLM_MODEL"] = "gpt-5.4-mini"   # smoke テスト固定（.env の独自設定を上書き）
$smokeEnvironment["L2_ENABLE_RAG"] = "false"
$smokeEnvironment["L2_KB_PATH"] = $IndexDir
$smokeEnvironment["L2_RAG_TOP_K"] = "3"
if ($env:OPENAI_API_KEY) {
    # セッション変数がクォート付きで設定されていた場合に除去する
    $smokeEnvironment["OPENAI_API_KEY"] = $env:OPENAI_API_KEY.Trim().Trim('"').Trim("'")
}

Write-Info ""
Write-Info "real LLM モードで実行します（STT/TTS はダミー）"

$SID_off = "grounded-off-$RunStamp"
$SID_on = "grounded-on-$RunStamp"
$savedEnvironment = Set-ScopedEnvironment -Variables $smokeEnvironment
try {
    # ─── G-E2E-1 / G-E2E-2(off): RAG off でコアイベントが揃う ───────

    Write-Info ""
    Write-Check "G-E2E-1 / G-E2E-2(off): L2_ENABLE_RAG=false でコアイベントを確認"

    if (-not (Invoke-Emitter -Text "Think-AI Lab.について教えてください" -StreamId $SID_off)) {
        Fail "L2 エミッタ実行失敗 (RAG off): 上記の出力を確認してください"
    } else {
        $payload_off = Test-CoreTimeline -Label "RAG off" -StreamId $SID_off
        if ($payload_off) {
            if ((Get-JsonProperty -Object $payload_off -Name "rag_used") -eq $false) {
                Write-Ok "RAG off: rag_used=false を確認"
            } else {
                Fail "RAG off: rag_used が false ではありません"
            }
            $answerModeOff = Get-JsonProperty -Object $payload_off -Name "answer_mode"
            if ($answerModeOff -eq "fallback") {
                Write-Ok "RAG off: answer_mode=fallback を確認"
            } else {
                Fail "RAG off: answer_mode=$answerModeOff（期待: fallback）"
            }
        } else {
            Fail "RAG off: llm.final payload が取得できません"
        }
    }

    # ─── G-E2E-2(on) / G-E2E-3 / G-E2E-4: RAG on で知識反映を確認 ──

    Write-Info ""
    Write-Check "G-E2E-2(on) / G-E2E-3 / G-E2E-4: L2_ENABLE_RAG=true で知識反映を確認"

    $env:L2_ENABLE_RAG = "true"

    if (-not (Invoke-Emitter -Text "Think-AI Lab.のメンバーを教えてください" -StreamId $SID_on)) {
        Fail "L2 エミッタ実行失敗 (RAG on): 上記の出力を確認してください"
    } else {
        $payload_on = Test-CoreTimeline -Label "RAG on" -StreamId $SID_on
        if ($payload_on) {
            # G-E2E-3: 知識反映（rag_used=true / answer_mode=grounded）
            if ((Get-JsonProperty -Object $payload_on -Name "rag_used") -eq $true) {
                Write-Ok "G-E2E-3: rag_used=true を確認（知識参照あり）"
            } else {
                Fail "G-E2E-3: rag_used が true ではありません（index が正しく読まれていない可能性）"
            }
            $answerModeOn = Get-JsonProperty -Object $payload_on -Name "answer_mode"
            if ($answerModeOn -eq "grounded") {
                Write-Ok "G-E2E-3: answer_mode=grounded を確認"
            } else {
                Fail "G-E2E-3: answer_mode=$answerModeOn（期待: grounded）"
            }

            # G-E2E-4: 観測可能性（retrieval_latency_ms / retrieved_doc_count）
            $latency = Get-JsonProperty -Object $payload_on -Name "retrieval_latency_ms"
            if ($null -ne $latency -and $latency -ge 0) {
                Write-Ok "G-E2E-4: retrieval_latency_ms=$latency ms を確認"
            } else {
                Fail "G-E2E-4: retrieval_latency_ms が記録されていません"
            }
            $docCount = Get-JsonProperty -Object $payload_on -Name "retrieved_doc_count"
            if ($null -ne $docCount -and $docCount -gt 0) {
                Write-Ok "G-E2E-4: retrieved_doc_count=$docCount を確認"
            } else {
                Fail "G-E2E-4: retrieved_doc_count が 0 です"
            }
            $docIds = @(Get-JsonProperty -Object $payload_on -Name "retrieved_doc_ids" | Where-Object { $_ })
            if ($docIds.Count -gt 0) {
                Write-Ok "G-E2E-4: retrieved_doc_ids=$($docIds -join ', ') を確認"
            } else {
                Fail "G-E2E-4: retrieved_doc_ids が空です"
            }
        } else {
            Fail "RAG on: llm.final payload が取得できません"
        }
    }

    # ─── debug artifacts 確認 ────────────────────────────────────

    Write-Info ""
    Write-Check "debug artifacts の出力確認 ($LogDir)"

    foreach ($artifact in @("stt_output.json", "retrieval.json", "llm_prompt.txt", "llm_response.txt")) {
        if (Test-Path -LiteralPath (Join-Path $LogDir $artifact)) {
            Write-Ok "$artifact が存在します"
        } else {
            Fail "$artifact が見つかりません"
        }
    }

    # retrieval.json の内容チェック
    $retrievalPath = Join-Path $LogDir "retrieval.json"
    if (Test-Path -LiteralPath $retrievalPath) {
        $retrieval = Get-Content -LiteralPath $retrievalPath -Raw | ConvertFrom-Json
        $retrievalResults = @(Get-JsonProperty -Object $retrieval -Name "results" | Where-Object { $_ })
        if ((Get-JsonProperty -Object $retrieval -Name "rag_enabled") -eq $true -and $retrievalResults.Count -gt 0) {
            Write-Ok "retrieval.json に検索結果が記録されています（$($retrievalResults.Count) 件）"
        } else {
            Fail "retrieval.json の内容が不正です"
        }
    }
} finally {
    # WHY: 同じシェルで次に run_loop を流したとき、L2_USE_REAL_* や空の OBS 設定が残らないように戻す。
    Restore-ScopedEnvironment -Saved $savedEnvironment
}

# ─── 最終結果 ─────────────────────────────────────────────────────

Write-Info ""
Write-Info "=== 結果 ==="
if ($allPass) {
    Remove-Item -LiteralPath $LogDir -Recurse -Force -ErrorAction SilentlyContinue
    Write-Ok "PASS — G-E2E-1〜G-E2E-4 の完了条件をすべて満たしています"
    Write-Ok "  RAG off stream_id: $SID_off"
    Write-Ok "  RAG on  stream_id: $SID_on"
    exit 0
}
Write-Fail "FAIL — 一部の条件を満たしていません。上記のログを確認してください。"
Write-Info "debug artifacts: $LogDir"
exit 1
