#Requires -Version 7.5

<#
.SYNOPSIS
    A.I.byss Suite — real E2E スモークテスト

.DESCRIPTION
    Redis / C2 / V2 が起動済みの状態で
    L2 エミッタを実行し、C2 タイムラインで 1 往復分のイベントを判定する。
    既定の向き先は dev で、本番の正史を汚さない。

    【判定】
    - utterance.final, llm.final, tts.done が各 1 件
    - V2 起動時は links に tts.done を持つ hud.caption が 1 件
    - stream_idx が 0 からの連番
    全体の件数は見ない（補助イベントは機能の追加で増えるため）。

    発話を流す前に、C2 と V2 の /health の stream を -StreamKey と比べる。違うか、stream がなければ
    （古いプロセス）理由を出して exit 1 で止まる。

    【前提】
    - Redis     : aibyss-workspace で docker compose up -d 済み
    - C2        : http://127.0.0.1:8101 で起動済み（/health が 200）
    - V2        : 起動済み（任意。動いていなければ hud.caption を判定しない）
    - VOICEVOX  : http://127.0.0.1:15021 で起動済み（real TTS の場合のみ）

    【環境変数】
    環境の変更はこのスクリプトの間だけ有効で、終わると元へ戻す。
    - REDIS_STREAM_KEY  : -StreamKey の値
    - L2_OBS_WS_URL     : 空文字（実際の OBS へ接続しない）
    - LANGSMITH_TRACING : false
    - 継承した LLM の接続先 : 外す
    - L2_USE_REAL_*     : -Mode に合わせる

.PARAMETER Mode
    "dummy"  : ダミーモード（real API 不使用。デフォルト）
    "real"   : real STT + real LLM + real TTS（OPENAI_API_KEY + VOICEVOX 必須）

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
    # ダミーモード（API キー不要、dev へ流す）
    .\scripts\smoke-real-e2e.ps1

    # real モード
    .\scripts\smoke-real-e2e.ps1 -Mode real

    # 本番へ流す（発話が正史に残る）
    .\scripts\smoke-real-e2e.ps1 -C2Url http://127.0.0.1:8100 -StreamKey aibyss:events -AllowProd

.NOTES
    終了コード: 0 = PASS / 1 = FAIL / 2 = 本番への実行を拒否
    詳細は docs/plan/real-e2e.md を参照。
#>

param(
    [ValidateSet("dummy", "real")]
    [string]$Mode = "dummy",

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

function New-SampleWav {
    <#
    .SYNOPSIS
        real モードで読む 1 秒 / 440 Hz の WAV がなければ生成する。

    .PARAMETER Path
        WAV の保存先。

    .OUTPUTS
        bool（用意できたか）
    #>
    param([Parameter(Mandatory)][string]$Path)

    if (Test-Path -LiteralPath $Path) {
        Write-Ok "サンプル WAV が存在します: $Path"
        return $true
    }

    Write-Info "サンプル WAV を生成します: $Path"
    $genScript = @"
import wave, struct, math, pathlib
p = pathlib.Path(r'$Path')
p.parent.mkdir(parents=True, exist_ok=True)
with wave.open(str(p), 'w') as wf:
    wf.setnchannels(1); wf.setsampwidth(2); wf.setframerate(16000)
    frames = [struct.pack('<h', int(32767 * math.sin(2*math.pi*440*t/16000)))
              for t in range(16000)]
    wf.writeframes(b''.join(frames))
print('generated:', p)
"@
    uv run --frozen --all-extras python -c $genScript | Out-Host
    if ($LASTEXITCODE -ne 0) {
        Write-Fail "サンプル WAV を生成できません (exit $LASTEXITCODE)"
        return $false
    }
    Write-Ok "サンプル WAV を生成しました: $Path"
    return $true
}

function Invoke-SmokeRun {
    <#
    .SYNOPSIS
        L2 エミッタを流し、C2 のタイムラインを判定する。

    .DESCRIPTION
        WHY: 関数へ分けているのは、失敗で途中から抜けても呼び出し側の finally で環境を戻し、
        終了コードを必ず返すため（スクリプト直下の return は exit 0 になってしまう）。
        uv の標準出力は戻り値へ混ざらないよう、Out-Host で画面へ流す。

    .PARAMETER StreamId
        今回の stream_id。

    .PARAMETER V2Running
        V2 が動いているか。

    .OUTPUTS
        int（終了コード）
    #>
    param(
        [Parameter(Mandatory)][string]$StreamId,
        [bool]$V2Running = $false
    )

    Push-Location -LiteralPath $L2Dir
    try {
        Write-Info ""
        Write-Info "=== L2 エミッタ実行 (stream_id=$StreamId) ==="

        # WHY: 素の uv run は配信前に解決器を走らせ、lock と違う依存へ入れ替えることがある。
        if ($Mode -eq "real") {
            $sampleWav = Join-Path (Join-Path $L2Dir "samples") "smoke_test.wav"
            if (-not (New-SampleWav -Path $sampleWav)) {
                return 1
            }
            uv run --frozen --all-extras python -m lab_lounge.emitter --audio-file $sampleWav --stream-id $StreamId | Out-Host
        } else {
            uv run --frozen --all-extras python -m lab_lounge.emitter "スモークテスト発話" --stream-id $StreamId | Out-Host
        }
        if ($LASTEXITCODE -ne 0) {
            Write-Fail "L2 エミッタの実行に失敗しました (exit $LASTEXITCODE)"
            return 1
        }

        Write-Info ""
        Write-Info "=== C2 タイムライン確認 (stream_id=$StreamId) ==="

        $result = Wait-SmokeTimeline -C2Url $C2Url -StreamId $StreamId -V2Running $V2Running -TimeoutSec $TimelineTimeoutSec
        if (-not $result.Reachable) {
            Write-Fail "C2 タイムライン取得に失敗しました ($C2Url)"
            return 1
        }

        Write-Info "取得イベント:"
        $result.Events | ForEach-Object { Write-Info "  - [$($_.stream_idx)] $($_.type)" }

        if ($result.Problems.Count -gt 0) {
            $result.Problems | ForEach-Object { Write-Fail $_ }
            return 1
        }

        if ($V2Running) {
            Write-Info ""
            Write-Info "HUD 確認: ブラウザで $V2Url を開いてください。"
            Write-Info "字幕エリアに LLM 応答テキストが表示されれば成功です。"
        }
        return 0
    } finally {
        Pop-Location
    }
}

# ─── 前提チェック ────────────────────────────────────────────────

Write-Info "=== A.I.byss real E2E スモークテスト (mode=$Mode) ==="
Write-Info ""

# WHY: どこへも接続しないうちに止める。本番への誤爆は、最初に弾くのが一番安全。
$refusal = Get-SmokeTargetRefusal -C2Url $C2Url -StreamKey $StreamKey -AllowProd:$AllowProd
if ($refusal) {
    Write-Fail $refusal
    exit 2
}
Write-Ok "向き先: C2=$C2Url / stream=$StreamKey"

# L2 ディレクトリ存在確認
$resolvedL2 = Resolve-Path $L2Dir -ErrorAction SilentlyContinue
if (-not $resolvedL2) {
    Write-Fail "aibyss-lab-lounge が見つかりません。-L2Dir を指定してください。"
    exit 1
}
$L2Dir = $resolvedL2.Path
Write-Ok "L2 dir: $L2Dir"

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

# ─── 環境の準備 ─────────────────────────────────────────────────

$smokeEnvironment = Get-SmokeBaseEnvironment -C2Url $C2Url -StreamKey $StreamKey
if ($Mode -eq "real") {
    if (-not $env:OPENAI_API_KEY -and -not (Get-DotEnvValue -Path (Join-Path $L2Dir ".env") -Name "OPENAI_API_KEY")) {
        Write-Fail "OPENAI_API_KEY が未設定です。PowerShell セッションか L2 の .env に設定してください。"
        exit 1
    }
    $smokeEnvironment["L2_USE_REAL_STT"] = "true"
    $smokeEnvironment["L2_USE_REAL_LLM"] = "true"
    $smokeEnvironment["L2_USE_REAL_TTS"] = "true"
    $ttsDefaults = @{
        L2_TTS_PROVIDER   = "voicevox"
        L2_TTS_VOICE      = "89"
        L2_TTS_SPEAKER    = "Voidoll"
        L2_TTS_OUTPUT_DIR = "./data/audio"
    }
    foreach ($name in $ttsDefaults.Keys) {
        if (-not [Environment]::GetEnvironmentVariable($name)) {
            $smokeEnvironment[$name] = $ttsDefaults[$name]
        }
    }
    Write-Info "real モード: L2_USE_REAL_STT/LLM/TTS=true"
} else {
    # ダミーモード: .env に real 設定が残っていても上書きして確実にダミーで動かす
    $smokeEnvironment["L2_USE_REAL_LLM"] = "false"
    $smokeEnvironment["L2_USE_REAL_STT"] = "false"
    $smokeEnvironment["L2_USE_REAL_TTS"] = "false"
    Write-Info "ダミーモード: API キー不要 (L2_USE_REAL_LLM/STT/TTS=false)"
}

# ─── 実行 ───────────────────────────────────────────────────────

$SID = "smoke-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
$exitCode = 1
$savedEnvironment = Set-ScopedEnvironment -Variables $smokeEnvironment
try {
    $exitCode = Invoke-SmokeRun -StreamId $SID -V2Running ($v2State -eq "running")
} finally {
    # WHY: 同じシェルで次に run_loop を流したとき、L2_USE_REAL_* や空の OBS 設定が残らないように戻す。
    Restore-ScopedEnvironment -Saved $savedEnvironment
}

# ─── 最終結果 ─────────────────────────────────────────────────────

Write-Info ""
Write-Info "=== 結果 ==="
if ($exitCode -eq 0) {
    Write-Ok "PASS — 1 往復のイベントが C2 に保存されました"
    Write-Ok "stream_id: $SID"
} else {
    Write-Fail "FAIL — 上の項目を確認してください (stream_id: $SID)"
}
exit $exitCode
