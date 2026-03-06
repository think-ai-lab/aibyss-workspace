# Architecture — A.I.byss Suite

> v0.1 (2026-03-02) — 暫定。実装が進んだら更新する。

---

## 1. 全体像

A.I.byss Suite は、音声対話型 AI アシスタントのためのツール群です。  
Lab Lounge が runtime の中心として動作し、**Event Bus** 経由で Coral Chronicle・Nautilus V2 に状態を伝播します。

※ 音声そのもの（PCM/WAV 等）はイベントに載せず、OS の音声デバイス / ファイル参照など **別経路（out-of-band）** で扱います。

```

User speaks / types
│
▼
┌─────────────────────┐
│    Lab Lounge       │  publish: utterance.final / llm.final
│                     │           tts.done / metric.* など
│─────────────────────│
│  STT (ASR)          │
│  LLM inference      │
│  TTS synthesis      │
│  Tool calls         │
│  Turn management    │
└──────────┬──────────┘
│ events
▼
┌──────────────────────────────────────────────────────────┐
│                       Event Bus                          │
│        (Redis Streams / NATS / 暫定: in-process)         │
└──────────────────┬────────────────────┬─────────────────┘
│                    │
subscribe  │                    │  subscribe
▼                    ▼
┌───────────────────────────┐  ┌────────────────────────┐
│    Coral Chronicle        │  │     Nautilus V2        │
│                           │  │                        │
│───────────────────────────│  │────────────────────────│
│  ┌───────────────────┐    │  │  OBS / HUD Overlay     │
│  │  RAW store        │    │  │  caption / chat / state │
│  │  (append-only)    │    │  │                        │
│  └───────────────────┘    │  │  publish(任意):         │
│  ┌───────────────────┐    │  │  hud.caption            │
│  │  Derivers (将来)  │    │  │  highlight.* / mod.*    │
│  │  NOTE / Index /   │    │  │  (操作/表示状態の記録)  │
│  │  Embeddings       │    │  └────────────────────────┘
│  └───────────────────┘    │
│  Ingest / Search / Replay │
└───────────────────────────┘

```

---

## 2. サービス責務

| 識別子 | リポジトリ | 主な責務 |
|--------|-----------|---------|
| **L2** | `aibyss-lab-lounge` | 音声/テキスト入力受付・STT(ASR)・LLM 推論・TTS 合成・ツール呼び出し・会話ターン管理・イベント発行（runtime 中心） |
| **C2** | `aibyss-coral-chronicle` | Event ingest・append-only RAW 永続化（正史）・索引/検索・リプレイ。将来: Derivers（NOTE/Embedding/集計） |
| **V2** | `aibyss-nautilus-v2` | OBS/HUD 可視化。Event Bus を購読して字幕・チャット・状態を表示。必要に応じて操作イベント（highlight/mod）や表示状態イベント（hud.caption）を発行 |

> **Coral Chronicle RAW store** は独立したサービスではなく、Coral Chronicle 内部の append-only ストレージ層です。

---

## 3. イベントフロー（典型的な一発話）

「発話→応答→読み上げ」の最小ターンを、イベントの観点で表します。

```

User speaks
│
▼
[Lab Lounge] STT (ASR)
├── publish: utterance.final ─────────► (Bus) ─► [Coral Chronicle] RAW append
│                                     (Bus) ─► [Nautilus V2] 字幕/状態を更新
│                                                   └─(任意) publish: hud.caption
▼
[Lab Lounge] LLM 推論
├── publish: llm.final ───────────► (Bus) ─► [Coral Chronicle] RAW append
│                                     (Bus) ─► [Nautilus V2] 表示を更新
│                                                   └─(任意) publish: hud.caption
▼
[Lab Lounge] TTS 合成
├── publish: tts.done ────────────► (Bus) ─► [Coral Chronicle] RAW append（音声参照など）
│                                     (Bus) ─► [Nautilus V2] 状態表示を更新
│                                                   └─(任意) publish: hud.caption
▼
User hears audio  （音声は out-of-band）

````

**補足**
- Lab Lounge は各ステップでレイテンシ等を計測し、`metric.*` イベントを publish できます（評価専用サービスではありません）。
- Coral Chronicle は RAW 保存のほか、将来的に Derivers（NOTE/Embedding/集計）を非同期生成します。
- Nautilus V2 は購読専用が基本ですが、操作の監査やリプレイ用途のために `hud.caption` を出す設計も可能です（v0.1では「任意」）。

---

## 4. Event Envelope

全イベントは `specs/event-envelope-0.1.schema.json` のスキーマに準拠します。

v0.1 スキーマの要点：
- `event_id` は **UUID (v4/v7) または ULID**（`oneOf` で両形式を許容）
- `source` は **文字列**（送信元サービス識別子）
- `links` は **UUID または ULID の配列**（関連 event_id。重複不可）
- エンベロープ直下は `additionalProperties: false`（未定義キーは受け付けない）

```jsonc
{
  "ver": "0.1",
  "event_id": "3fa85f64-5717-4562-b3fc-2c963f66afa6", // UUID
  "ts": "2026-03-02T10:00:01.123Z",                  // ISO 8601 / UTC
  "stream_id": "stream-voice-001",
  "session_id": "sess-20260302-abc",
  "trace_id": "4bf92f35-77b3-4da6-a3ce-929d0e0e4736", // UUID
  "type": "utterance.final",                         // <domain>.<action> 形式
  "source": "lab-lounge",                            // 送信元サービス識別子（文字列）
  "payload": { /* type ごとに異なる */ },

  "seq": 1,                                          // 任意: 0以上の整数
  "links": [
    "b2c1f1a6-3d38-4b0b-9d7a-0fd1a7d3b0dd"
  ]
}
````

**seq の運用メモ（v0.1の推奨解釈）**

* `seq` は「**publisher（source）側の連番**」として扱うのが安全です（例: `(session_id, source)` 内で単調増加）。
* システム全体の並び替えは `ts` と `event_id` を基準に復元します（Event Bus は順不同の可能性があるため）。

詳細スキーマ → [`../specs/event-envelope-0.1.schema.json`](../specs/event-envelope-0.1.schema.json)
サンプル → [`../specs/examples/`](../specs/examples/)
詳細設計 → [`./design/`](./design/) （system.md / lab-lounge.md / coral-chronicle.md / nautilus-v2.md）

---

## 5. サービス間通信方針

| 種別      | 用途           | 手段                              |
| ------- | ------------ | ------------------------------- |
| 非同期イベント | ストリーム状態遷移・通知 | Event Bus（上記スキーマ）               |
| 同期 API  | 設定取得・管理操作    | REST（OpenAPI 仕様は各リポ `docs/` 以下） |
| バルク転送   | 音声ファイル・実験データ | オブジェクトストレージ直接（S3 / MinIO 予定―開発環境は MinIO を Docker で起動）    |

---

## 6. 未決事項 (TBD)

* Event Bus 実装の確定（Redis Streams vs NATS vs その他）― 確定後は Docker Compose で起動（詳細は `design/system.md` § 5.6）
* 認証・認可の境界設計
* マルチテナント / セッション分離の方針
* Coral Chronicle RAW の保持期間ポリシー
* Coral Chronicle Derivers の実行タイミング（同期 ingest 時 vs 非同期バッチ）
* Nautilus V2 の操作イベント（`highlight.*` / `mod.*`）の payload 設計
* v0.2以降の拡張案：
  * `source` を object（app/node/pid/version 等）へ拡張
  * `links` を役割付き（parent/caused_by/related）へ拡張
