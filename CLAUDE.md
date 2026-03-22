# CLAUDE.md — A.I.byss Suite 開発ガイド

> このファイルは Claude Code / VSCode Claude 拡張機能が自動的に読み込むプロジェクト指示書です。
> 最終更新: 2026-03-22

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

## 現在のスプリント: Grounded E2E v1

### ゴール

**「知識参照つき 1 往復」が text / audio-file / mic の 3 経路で壊れず通ること。**

### 完了条件

| # | 条件 |
|---|------|
| G-E2E-1 | 既存 Real E2E v1 の受け入れ条件（R-1〜R-5）が落ちない |
| G-E2E-2 | `L2_ENABLE_RAG=true/false` で切り替えられる |
| G-E2E-3 | seed corpus に入れた内容について、RAG on 時に知識反映された応答が返る |
| G-E2E-4 | retrieval の有無と所要時間が LangSmith / ローカルログから追える |

### 設計方針（重要）

- **公開イベント契約は 4 件のまま変えない**（utterance.final / llm.final / tts.done / hud.caption）
- `retrieval.done` は今スプリントでは追加しない → `llm.final` のメタデータと LangSmith / debug logs で retrieval を見える化する
- **RAG は L2 ローカル実装で先に成立させる** → 将来 C2 側へ差し替えられるよう Retriever だけ抽象化
- RAG が失敗しても **非 RAG で会話は成立する**（fallback 必須）
- query rewrite なし / STT テキストをそのまま query / top-k 固定

### ToDo（実施順）

1. **P0: semantic smoke WAV** — 実発話 WAV を用意し STT 検証
2. **P0: TTS 既定路線を WAV 寄せ** — voicevox を標準扱い、edge-tts の扱いを明記
3. **P0: silence threshold 校正導線** — `scripts/calibrate_silence.py` を追加
4. **P1: seed corpus** — `aibyss-workspace/docs/kb/*.md` に 6〜30 文書
5. **P1: 配置ルール** — 真実源: workspace/docs/kb/ → 実行用: lab-lounge/data/index/
6. **P2: Retriever interface** — `src/lab_lounge/retriever.py`（抽象化）
7. **P2: KB Loader** — `src/lab_lounge/kb_loader.py`（Markdown 読み込み + チャンク化）
8. **P2: Index Builder** — `scripts/build_index.py`（seed docs → index 生成）
9. **P2: Pipeline 拡張** — `STT → Retrieve(optional) → LLM → TTS`
10. **P2: Feature Flags** — `L2_ENABLE_RAG` / `L2_RAG_TOP_K` / `L2_KB_PATH`
11. **P3: 観測メトリクス** — rag_used / retrieval_latency_ms / retrieved_doc_count / retrieved_doc_ids / answer_mode
12. **P3: debug artifacts** — `logs/stt_output.json` / `logs/retrieval.json` / `logs/llm_prompt.txt` / `logs/llm_response.txt`
13. **P4: grounded-e2e runbook** — `docs/plan/grounded-e2e.md`
14. **P4: smoke script** — `scripts/smoke-grounded-e2e.ps1`
15. **P4: テスト** — `tests/test_retriever.py` / `tests/test_rag_pipeline.py`

### 今スプリントでは後回し

- `retrieval.done` の公開イベント化
- C2 ネイティブ embedding / NOTE / index 実装
- VAD / push-to-talk
- マルチエージェント協調
- UI 演出の磨き込み
- 長期記憶

---

## 技術スタック

| サービス | 言語/ランタイム | 主要ライブラリ |
|---------|--------------|-------------|
| L2 | Python 3.11+ / uv | OpenAI API, LangSmith, Redis, VOICEVOX |
| C2 | Python 3.11+ / uv | FastAPI, SQLite, Redis |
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
# 今スプリントで追加予定:
L2_ENABLE_RAG=false
L2_RAG_TOP_K=3
L2_KB_PATH=./data/index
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
| **Grounded E2E スプリント計画** | **`docs/plan/grounded-e2e.md`** |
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
