# A.I.byss Suite — 全体概要

Think-AI Lab. の配信用ツール群。深海 × AI をテーマとした AITuber 配信を支える 3 つのコアサービスで構成される。

## サービス構成

| サービス | 識別子 | 役割 |
|---------|--------|------|
| **Lab-Lounge** | L2 | 会話ランタイム（STT / LLM / TTS / イベント発行） |
| **Coral Chronicle** | C2 | 歴史書（append-only RAW 永続化 / タイムライン / 検索） |
| **Nautilus V2** | V2 | 操舵輪（HUD 字幕 / コメント潮流可視化） |

## データフロー

```
L2 ──(emit_event: XADD)──► Redis Streams ──► C2 RAW store（append-only / 正史）
                                               │
L2 ──(retrieve: RAG)◄─────────────────────────┤ NOTE / Index（派生）
                                               │         ▲
V2 ──(分析結果 NOTE)───────────────────────────┘─────────┘
V2 ──(query_timeline)◄──── C2 REST API
```

## イベントフロー（確立済み）

配信中の 1 往復会話で発行されるイベント:

```
utterance.final → llm.final → tts.done → hud.caption
 (L2: 発行)      (L2: 発行)  (L2: 発行)  (V2: 発行)
```

これら 4 イベントはすべて **Coral Chronicle (C2)** が受信・永続化する。

## Event Envelope（v0.1）

すべてのイベントは以下の共通フォーマットで発行される:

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

- `event_id`: UUID v4。イベントの一意識別子。重複排除に使用。
- `stream_id`: 配信セッション単位の識別子。タイムライン取得に使用。
- `links`: 因果関係を持つ先行イベントの `event_id` リスト。
- `seq`: 同一 `(session_id, source)` 内の連番。全体順序には使わない。

## 技術スタック

| サービス | 言語 / ランタイム | 主要依存 |
|---------|---------------|---------|
| L2 | Python 3.11+ / uv | OpenAI API, LangSmith, Redis, VOICEVOX |
| C2 | Python 3.11+ / uv | FastAPI, SQLite, Redis |
| V2 | Node.js 20+ / TypeScript / pnpm | AJV v8, Redis, SSE |
| インフラ | Docker Compose | Redis 7-alpine |

## Guardrails（設計上の制約）

| # | 内容 |
|---|------|
| G-1 | `stream_idx` は C2 の専権事項。L2/V2 が付与しない |
| G-2 | `POST /events` は正規経路ではない。正規は Redis Streams XADD のみ |
| G-3 | `seq` を全体ソートキーに使わない。全体順序は `stream_idx` |

## ローカル起動順序

```
1. Redis       ← docker compose up -d（aibyss-workspace）
2. VOICEVOX    ← docker run -p 50021:50021 voicevox/voicevox_engine:latest
3. C2          ← uvicorn coral_chronicle.main:app --port 8100
4. V2          ← pnpm dev
5. L2          ← uv run python -m lab_lounge.emitter "テキスト"
```
