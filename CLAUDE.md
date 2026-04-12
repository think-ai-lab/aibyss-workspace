# CLAUDE.md — A.I.byss Suite 開発ガイド

> このファイルは Claude Code / VSCode Claude 拡張機能が自動的に読み込むプロジェクト指示書です。
> 最終更新: 2026-04-12

---

## プロジェクト概要

**A.I.byss Suite** は Think-AI Lab. の配信用ツール群。深海×AI をテーマとした AITuber 配信を支える 3 つのコアサービスと統合ワークスペースで構成される。

### リポジトリ構成

```
repos/
  aibyss-workspace/      ← 港。共通ドキュメント・スキーマ・テンプレート（このリポ）
  aibyss-lab-lounge/     ← L2。会話ランタイム（STT / LLM / TTS / イベント発行）
  aibyss-coral-chronicle/ ← C2。歴史書（append-only RAW 永続化 / timeline / 検索）
  aibyss-nautilus-v2/    ← V2。操舵輪（HUD 字幕 / コメント潮流可視化）
```

### データフロー

```
L2 ──(emit_event: XADD)──► Redis Streams ──► C2 RAW store（append-only / 正史）
                                                │
L2 ──(retrieve: 将来RAG)◄──────────────────────┤ NOTE / Index（派生）
                                                │         ▲
V2 ──(分析結果 NOTE)────────────────────────────┘─────────┘
V2 ──(query_timeline)◄─── C2 REST API
```

### イベントフロー（Walking Skeleton で確立済み）

```
utterance.final → llm.final → tts.done → hud.caption
 (L2: source)    (L2: source) (L2: source) (V2: source)
```

---

## 最新のスプリント: Axis C — C2 意味検索導入 + L2 演出改善 ✅ 完了 (2026-04-12)

### 主な成果
- C2: sqlite-vec + voyage-4-large による意味検索 (v0.2)、Embedding Deriver、reindex CLI
- L2: RRF merge (CompositeRetriever)、フィラー emotion/pose 対応、WAV ストリーミング再生、立ち絵タイミング同期
- テスト: C2 **121 passed** / L2 **586 passed**
- 詳細: Notion [Sprint: Axis C](https://www.notion.so/33fe38612fe8818ca07af66a6d0bc3cf) 参照

---

## 過去スプリント: Axis A — マルチキャラクター対応 ✅ 完了 (2026-03-29)

### ゴール

**単一キャラクター応答からマルチキャラクター応答へ拡張し、ライブ配信に近づく。**

### 完了条件（全 PASS）

| # | 条件 | 結果 |
|---|------|------|
| AX-1 | 既存 47 テスト + Real E2E v1 受け入れ条件維持 | ✅ 245 テスト全通過 |
| AX-2 | `run_pipeline("ミミ様、...")` → mimi のシステムプロンプト + TTS ボイスで応答 | ✅ |
| AX-3 | `run_pipeline("ちさめさん、...")` → chisame へルーティング | ✅ |
| AX-4 | `run_pipeline("こんにちは")` → デフォルトキャラクターで応答 | ✅ |
| AX-5 | `tts.done` payload の `speaker` がキャラクター slug | ✅ |
| AX-6 | Porcupine ウェイクワード検知で正しいキャラクターが特定される | ✅ |
| AX-7 | `run_loop.py` でウェイクワード → 録音 → STT → Pipeline → TTS → 再生のループ | ✅ |
| AX-8 | VOICEPEAK プロバイダで音声合成が動作する | ✅ |
| AX-9 | 全 3 イベントがスキーマ検証を通過 | ✅ |
| AX-10 | 新規テスト 15 件以上 | ✅ 33 件新規 |

### 新規ファイル

- `src/lab_lounge/characters.py` — CharacterConfig レジストリ（5 キャラ）
- `src/lab_lounge/router.py` — 発話ルーティング
- `src/lab_lounge/wake_word.py` — Porcupine ウェイクワード検知
- `src/lab_lounge/run_loop.py` — 連続ループ CLI

### 次スプリント候補

- マルチエージェント協調 / LangGraph state machine
- 素材収集モード
- C2 NOTE / Index / VectorDB
- コメント取得（YouTube / Twitch API）

---

## 技術スタック

| サービス | 言語/ランタイム | 主要ライブラリ |
|---------|--------------|-------------|
| L2 | Python 3.11+ / uv | OpenAI API, LangSmith, Redis, VOICEPEAK, obsws-python |
| C2 | Python 3.11+ / uv | FastAPI, SQLite, sqlite-vec, Voyage AI (httpx), Redis, numpy |
| V2 | Node.js 20+ / TypeScript / pnpm | AJV v8, Redis, SSE |
| WS | — | Docker Compose (Redis 7-alpine) |

### 起動順序（ローカル開発）

```
1. Redis    ← aibyss-workspace: docker compose up -d
2. VOICEVOX ← docker run --rm -p 50021:50021 voicevox/voicevox_engine:latest
3. C2       ← aibyss-coral-chronicle: uv run uvicorn coral_chronicle.main:app --host 0.0.0.0 --port 8100
4. V2       ← aibyss-nautilus-v2: pnpm dev
5. L2       ← aibyss-lab-lounge: uv run python -m lab_lounge.emitter "テキスト"
```

### L2 の主要環境変数

```env
OPENAI_API_KEY=sk-...
L2_USE_REAL_STT=true
L2_USE_REAL_LLM=true
L2_USE_REAL_TTS=true
L2_TTS_PROVIDER=voicevox
L2_TTS_VOICE=89
L2_TTS_SPEAKER=Voidoll
L2_TTS_OUTPUT_DIR=./data/audio
L2_TTS_VOICEVOX_URL=http://localhost:50021
L2_ENABLE_RAG=false
L2_RAG_TOP_K=3
L2_KB_PATH=./data/index
# Axis A で追加:
L2_DEFAULT_SPEAKER=octamaid
L2_PORCUPINE_ACCESS_KEY=...
L2_PORCUPINE_MODEL_DIR=./porcupine/
L2_TTS_VOICEPEAK_PATH=voicepeak
```

---

## Guardrails（絶対に守ること）

| # | 内容 |
|---|------|
| G-1 | `stream_idx` は C2 の専権事項。L2/V2 が付与しない |
| G-2 | `POST /events` は L2/V2 の正規経路ではない。正規は Redis Streams XADD のみ |
| G-3 | `seq` を全体ソートキーに使わない。全体順序は `stream_idx` |
| G-4 | Consumer Group 起動時の BUSYGROUP エラーを握り潰す |
| G-5 | Consumer は処理成功後にのみ XACK する |
| G-6 | V2 も `hud.caption` publish 前にスキーマ検証を通す |
| G-7 | `trace_id` は将来 W3C Trace Context に揃える |

---

## Event Envelope（v0.1）

```json
{
  "ver": "0.1",
  "event_id": "<UUID>",
  "ts": "<ISO 8601 UTC>",
  "stream_id": "<配信/音声ストリーム識別子>",
  "session_id": "<セッション識別子>",
  "trace_id": "<W3C Trace Context 推奨>",
  "type": "<domain>.<action>",
  "source": "<送信元サービス識別子>",
  "payload": {},
  "seq": 1,
  "links": ["<event_id>"]
}
```

スキーマ: `aibyss-workspace/specs/event-envelope-0.1.schema.json`

---

## 真実源テーブル

| 関心領域 | 真実源 |
|---------|--------|
| 実装進捗 / 受け入れ条件 / Guardrails | `docs/plan/walking-skeleton.md` |
| Real E2E 実行手順（Phase 1〜5） | `docs/plan/real-e2e.md` |
| Grounded E2E スプリント計画 | `docs/plan/grounded-e2e.md` |
| **Axis A スプリント計画 (最新)** | **Notion: Sprint: Axis A — マルチキャラクター対応** |
| サービス設計契約 | `docs/design/system.md` および各サービス設計 |
| Event Envelope フォーマット | `specs/event-envelope-0.1.schema.json` |
| seed corpus（知識ベース正本） | `docs/kb/*.md`（今スプリントで作成予定）|
| 各サービスの操作手順 | 各リポジトリの `README.md` |

---

## 完了済みフェーズ

| フェーズ | 内容 |
|---------|------|
| Walking Skeleton (Step 1-6) | Redis / C2 DB / Consumer / L2 エミッタ / V2 HUD / 全体スモーク |
| Real E2E v1 (Phase 1-5) | real STT / real LLM / real TTS / LangSmith / マイク入力 |
| Grounded E2E v1 | 最小 RAG 統合（seed corpus / retriever / fallback / debug artifacts / 47 テスト） |
| **Axis A: マルチキャラクター対応** | characters / router / wake_word / run_loop / VOICEPEAK / 245 テスト (2026-03-29) |
| **Axis A': 配信体験・レイテンシ改善** | フィラー / VAD WebRTC / 2nd TTS / ログサニタイズ / 450 テスト (2026-04-05) |
| **Axis B: 配信演出・会話基盤強化** | 立ち絵 OBS / 意図ゲート / C2 RAG v0.1 スケルトン / 573+52 テスト (2026-04-11) |
| **Axis C: C2 意味検索 + L2 演出改善** | sqlite-vec + Voyage / RRF / filler emotion / pose sync / 586+121 テスト (2026-04-12) |

### Real E2E v1 の受け入れ条件（維持必須）

| # | 内容 |
|---|------|
| R-1 | 4 イベントが C2 に保存される |
| R-2 | `GET /timeline` で total: 4、stream_idx 0/1/2/3 |
| R-3 | V2 ブラウザに字幕テキスト表示 |
| R-4 | LangSmith tracing on 時に LLM run 確認可能 |
| R-5 | audio-file path と mic path の両方で 1 往復成立 |

---

## コーディング規約

- Python: uv で依存管理。optional extras は `--extra stt` / `--extra llm` / `--extra tts` / `--extra mic` / `--extra obs` 形式
- Node.js: pnpm でパッケージ管理。TypeScript + ESNext
- テスト: Python は `uv run pytest -v`、Node.js は `pnpm test`（vitest）
- 環境変数: `.env.example` を各リポに用意。本番値は `.env`（gitignore 対象）
- スキーマ検証: イベント publish 前に必ず `event-envelope-0.1.schema.json` で検証
