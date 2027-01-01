# Real E2E 実行計画

> v0.1 (2026-03-15) — Walking Skeleton (Step 1〜6) + Phase 1〜5 完了後の real E2E 確認手順。

> **当時の計画です。いまの手順は [README](../../README.md)** を見てください。

---

## 目的

Phase 1〜5 の成果（real STT / real LLM / real TTS / LangSmith observability / mic 入力）を  
第三者が手元で再現できるように、**「テキスト入力 → audio-file 入力 → マイク入力」の 3 経路**と  
**4 イベント確認（C2 timeline / V2 HUD / LangSmith）** を 1 本の導線にまとめる。

---

## 受け入れ条件

| # | 内容 |
|---|------|
| R-1 | `utterance.final` / `llm.final` / `tts.done` / `hud.caption` の 4 イベントが C2 に保存される |
| R-2 | `GET /timeline?stream_id=<sid>` で `total: 4`、`stream_idx` が 0/1/2/3 で揃う |
| R-3 | V2 ブラウザ (`http://localhost:3200`) に字幕テキストが表示される |
| R-4 | LangSmith tracing on のとき、内部 LLM run が LangSmith で確認できる |
| R-5 | audio-file path と mic path の両方で 1 往復が成立する |

---

## 前提・必要リソース

| リソース | 用途 | 取得先 |
|---------|------|-------|
| Docker Desktop | Redis + VOICEVOX Engine 起動 | https://www.docker.com |
| VOICEVOX Engine | real TTS (WAV 出力) | `docker pull voicevox/voicevox_engine:cpu-0.26.0` |
| `OPENAI_API_KEY` | real STT (Whisper) + real LLM | OpenAI API |
| `LANGSMITH_API_KEY` | tracing（任意） | https://smith.langchain.com |
| Node.js 20+ / pnpm 9+ | V2 起動 | https://pnpm.io |
| Python 3.12+ / uv | L2 / C2 起動 | https://github.com/astral-sh/uv |

---

## ディレクトリ構成（前提）

```
repos/
  aibyss-workspace/          <- ここ / docker-compose.yml
  aibyss-lab-lounge/         <- L2
  aibyss-coral-chronicle/    <- C2
  aibyss-nautilus-v2/        <- V2
```

---

## 起動手順（必ず順番通りに）

### ターミナル 1 — Redis

```powershell
cd aibyss-workspace
docker compose up -d
docker compose exec redis redis-cli ping   # -> PONG
```

### ターミナル 2 — VOICEVOX Engine

```powershell
docker run --rm -p 127.0.0.1:15021:50021 voicevox/voicevox_engine:cpu-0.26.0
# "Application startup complete." が出るまで待つ (初回は image pull あり)
```

### ターミナル 3 — C2 (aibyss-coral-chronicle)

```powershell
cd aibyss-coral-chronicle
cp .env.example .env           # 初回のみ
uv sync
uv run uvicorn coral_chronicle.main:app --host 127.0.0.1 --port 8100
```

成功ログ: `Consumer Group 'cg-c2' を確認/作成しました`  
Swagger UI: http://localhost:8100/docs

### ターミナル 4 — V2 (aibyss-nautilus-v2)

```powershell
cd aibyss-nautilus-v2
pnpm install                   # 初回のみ
pnpm dev
```

成功ログ: `[v2] HUD サーバ起動: http://localhost:3200`  
ブラウザで http://localhost:3200 を開いておく（白い字幕エリアが待機中）。

---

## 経路 A — テキスト入力（ダミーモード・最速確認）

external API 不要。Redis / C2 / V2 が起動していれば動く。

```powershell
# ターミナル 5 — L2
cd aibyss-lab-lounge
cp .env.example .env           # 初回のみ
uv sync

uv run python -m lab_lounge.emitter "今日の天気を教えて"
```

出力された `stream_id` を使って C2 で確認（後述の「タイムライン確認」節を参照）。

---

## 経路 B — audio-file 入力（real STT・再現性優先）

サンプル WAV を用意してから実行する。  
**サンプル WAV の生成**（Python stdlib のみ。追加パッケージ不要）:

```powershell
# 1 秒の 440 Hz サイン波 WAV を生成（テスト用途。実際に発話した WAV でも可）
python -c "
import wave, struct, math
fn = 'samples/test_q.wav'
import pathlib; pathlib.Path('samples').mkdir(exist_ok=True)
with wave.open(fn, 'w') as wf:
    wf.setnchannels(1); wf.setsampwidth(2); wf.setframerate(16000)
    frames = [struct.pack('<h', int(32767 * math.sin(2*math.pi*440*t/16000))) for t in range(16000)]
    wf.writeframes(b''.join(frames))
print('Generated:', fn)
"
```

実行（real STT + real LLM + real TTS）:

```powershell
# 1. extra をインストール（初回のみ）
uv sync --extra stt --extra llm --extra tts

# 2. .env に以下が設定されていることを確認
#    OPENAI_API_KEY=sk-...
#    L2_USE_REAL_STT=true
#    L2_USE_REAL_LLM=true
#    L2_USE_REAL_TTS=true
#    L2_TTS_PROVIDER=voicevox
#    L2_TTS_VOICE=89
#    L2_TTS_SPEAKER=Voidoll
#    L2_TTS_OUTPUT_DIR=./data/audio
#    L2_TTS_VOICEVOX_URL=http://127.0.0.1:15021

# 3. stream-id を固定して実行（確認しやすいように）
$SID = "real-e2e-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
uv run python -m lab_lounge.emitter --audio-file samples/test_q.wav --stream-id $SID

# 4. stream_id を表示
Write-Host "stream_id: $SID"
```

期待するログ（抜粋）:

```
INFO  lab_lounge.stt    STT 開始: provider=openai lang=ja path=samples/test_q.wav
INFO  lab_lounge.stt    STT 完了: text_len=... lang=japanese
INFO  lab_lounge.llm    LLM 呼び出し完了: latency_ms=... output_tokens=...
INFO  lab_lounge.tts    TTS 完了: duration_ms=... audio_url=file:///...
  published: type=utterance.final event_id=...
  published: type=llm.final       event_id=...
  published: type=tts.done        event_id=...
```

---

## 経路 C — マイク入力（実機 1 往復・Phase 4）

VOICEVOX + OpenAI + マイク・スピーカーが揃った状態で実行する。

```powershell
# 1. extra をインストール（初回のみ）
uv sync --extra mic --extra stt --extra llm --extra tts

# 2. デバイス確認（任意）
uv run python -c "import sounddevice; print(sounddevice.query_devices())"

# 3. 5 秒録音して 1 往復
$SID = "mic-e2e-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
uv run python -m lab_lounge.run_once --stream-id $SID

# 4. stream_id を表示
Write-Host "stream_id: $SID"
```

実行後は「タイムライン確認」「HUD 確認」節の手順で確認する。

---

## タイムライン確認（C2）

```powershell
$SID = "<上記の stream_id>"

# 4 イベントを確認（utterance.final / llm.final / tts.done / hud.caption）
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$SID" | ConvertTo-Json -Depth 5
```

期待するレスポンス:

```json
{
  "events": [
    {"type": "utterance.final", "stream_idx": 0, "source": "lab-lounge", "...": "..."},
    {"type": "llm.final",       "stream_idx": 1, "source": "lab-lounge", "...": "..."},
    {"type": "tts.done",        "stream_idx": 2, "source": "lab-lounge", "...": "..."},
    {"type": "hud.caption",     "stream_idx": 3, "source": "nautilus-v2","...": "..."}
  ],
  "total": 4
}
```

> **注意**: ダミーモード（経路 A）では `total: 3`（hud.caption が加わるには V2 が起動済みである必要がある）。  
> V2 が起動していれば `tts.done` を受信して `hud.caption` を生成し、`total: 4` になる。

### links の確認（因果関係）

```powershell
$SID = "<stream_id>"
(Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$SID").events |
  Select-Object type, @{n='links';e={$_.links -join ', '}} | Format-Table
```

期待:
```
type             links
----             -----
utterance.final
llm.final        <utterance.final の event_id>
tts.done         <llm.final の event_id>
hud.caption      <tts.done の event_id>
```

---

## HUD 確認（V2）

1. ブラウザで http://localhost:3200 を開く
2. L2 エミッタを実行（経路 A/B/C のどれか）
3. しばらくすると字幕エリアに `llm.final.payload.text` のテキストが現れる

> `hud.caption.payload.text` は V2 が `tts.done.payload` の text を流用して生成する。  
> 字幕テキスト = LLM 応答テキスト（ダミーモードでは `"ダミー応答: <入力テキスト>"`）

---

## LangSmith 確認（Phase 5 / tracing on 時のみ）

LangSmith を使わない場合はこの節をスキップしてよい（全機能は `LANGSMITH_TRACING=false` のままでも動く）。

### セットアップ

```powershell
# 1. obs extra をインストール
uv sync --extra obs

# 2. .env に追加
#    LANGSMITH_TRACING=true
#    LANGSMITH_API_KEY=lsv2_pt_...
#    LANGSMITH_PROJECT=aibyss-lab-lounge
```

### audio-file E2E + LangSmith

```powershell
$env:LANGSMITH_TRACING = "true"
$SID = "ls-e2e-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
uv run python -m lab_lounge.emitter --audio-file samples/test_q.wav --stream-id $SID
Remove-Item Env:\LANGSMITH_TRACING
Write-Host "LangSmith: https://smith.langchain.com -> project 'aibyss-lab-lounge'"
Write-Host "stream_id filter: aibyss.stream_id = $SID"
```

実行後 https://smith.langchain.com → プロジェクト `aibyss-lab-lounge` を開くと:
- LLM run の latency / token 数が確認できる
- `aibyss.stream_id` / `aibyss.trace_id` でフィルタできる

---

## スモークテスト（自動化）

`scripts/smoke-real-e2e.ps1` を参照。

```powershell
cd aibyss-workspace
.\scripts\smoke-real-e2e.ps1
```

スクリプトは以下を確認する（既定の向き先は dev。本番は `-AllowProd` がないと拒否する）:
1. C2 / V2 の `/health` を確認（V2 が動いていなければ `hud.caption` の判定を外す）
2. L2 エミッタ実行（dummy はテキスト、`-Mode real` は audio-file path）
3. C2 timeline で判定: `utterance.final`, `llm.final`, `tts.done` が各 1 件、V2 起動時は `links` に `tts.done` を持つ `hud.caption` が 1 件、`stream_idx` が 0 からの連番（全体の件数は見ない）
4. 結果を PASS / FAIL で出力し、終了コードで返す（0 / 1、本番の拒否は 2）

使い方の全体は [README](../../README.md#1-往復を確かめる--スモークテスト) を参照。

---

## 最短コピペフロー（全サービス起動済みの場合）

```powershell
# aibyss-lab-lounge で実行
cd aibyss-lab-lounge
$SID = "quick-$(Get-Date -Format 'HHmmss')"

# 経路 A: ダミーモード（API キー不要）
uv run python -m lab_lounge.emitter "テスト発話" --stream-id $SID

# 確認
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$SID" |
  Select-Object -ExpandProperty total   # -> 3 (V2 あり) or 4
```

---

## 成功判定まとめ

| # | 確認内容 | コマンド | 期待 |
|---|---------|---------|------|
| R-1 | タイムライン件数 | `GET /timeline?stream_id=$SID` | `total: 4`（V2 起動時）|
| R-2 | stream_idx 連番 | 同上 | 0, 1, 2, 3（欠番なし）|
| R-3 | V2 HUD 字幕 | ブラウザ http://localhost:3200 | `llm.final.payload.text` が表示 |
| R-4 | LangSmith run | https://smith.langchain.com | LLM run が記録（tracing on 時）|
| R-5 | 3 経路全通し | A / B / C それぞれ実行 | published が 3 行出る |

---

## 関連ドキュメント

| ドキュメント | 場所 |
|------------|------|
| Walking Skeleton 計画 | [`docs/plan/walking-skeleton.md`](walking-skeleton.md) |
| システム設計 | [`docs/design/system.md`](../design/system.md) |
| Lab-Lounge 詳細設計 | [`docs/design/lab-lounge.md`](../design/lab-lounge.md) |
| Event Envelope スキーマ | [`specs/event-envelope-0.1.schema.json`](../../specs/event-envelope-0.1.schema.json) |
