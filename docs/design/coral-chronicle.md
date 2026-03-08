# Coral Chronicle 設計

> v0.1 (2026-03-04) — 実装前の初版。

---

## 1. 責務の要約

**Coral Chronicle は「歴史書」**。チャンネルの出来事を文脈付きで append-only に保存し、検索・分析・反省・企画に再利用できる基盤を提供する。

**やらないこと**: リアルタイム卻応 UI（→ Nautilus V2）・ライブ中の会話処理（→ Lab Lounge）。

---

## 2. 二層アーキテクチャ

```
  ┌──────────────────────────────────────────────────────────▶ 書き込み元
  │  Coral Chronicle                             Lab Lounge / Nautilus V2 / 外部
  │
  │  ┌──────────────────────────────────────┐
  │  │  Layer 1: RAW store                  │
  │  │  append-only / 不変 / 正史           │ ◄── append_event()
  │  │                                      │
  │  │  - utterance.final                   │
  │  │  - llm.final                         │
  │  │  - tts.done                          │
  │  │  - metric.*                          │
  │  │  - comment.ingested                  │
  │  │  - highlight.created                 │
  │  │  - mod.action                        │
  │  │  - hud.caption                       │
  │  │  - （その他 Event Envelope 準拠）    │
  │  └──────────────────────────────────────┘
  │              │
  │    非同期 Derivers（再生成可能）
  │              ▼
  │  ┌──────────────────────────────────────┐
  │  │  Layer 2: Derived Views              │ ◄── upsert_note()
  │  │  再生成可能 / 編集可                 │
  │  │                                      │
  │  │  - NOTE（要約・反省・決定事項）       │
  │  │  - Index（全文/ベクトル検索用）      │
  │  │  - Embeddings                        │
  │  │  - topic clusters（将来）            │
  │  │  - ハイライトカード                  │
  │  └──────────────────────────────────────┘
  │
  └──────────────────────────────────────────────────────────▶ 読み出し先
                                              Lab Lounge (RAG) / Nautilus V2 (反省会)
```

---

## 3. データモデル

### 3.1 RAW イベントレコード

全イベントは Event Envelope v0.1 を wrap したまま保存する。追加インデックスフィールドを Coral Chronicle が付与する。

```
RawEvent {
  // Event Envelope フィールド（変更不可）
  ver         : "0.1"
  event_id    : string (PK)
  ts          : datetime
  stream_id   : string
  session_id  : string
  trace_id    : string
  type        : string
  source      : string
  payload     : object
  seq         : int?
  links       : string[]?

  // Coral Chronicle が付与するフィールド（read model 用）
  ingested_at : datetime      // Coral Chronicle に届いた時刻
  stream_idx  : int           // Coral Chronicle への到着順（stream_id 内・重複排除済み）
                               // リプレイ・タイムライン・監査における正史順序はこのフィールドを使う
}
```

**重複排除**: `event_id` を主キーとし、同一 `event_id` の二重 append は無視。

### 3.2 NOTE レコード

Lab Lounge / Nautilus V2 が書き戻す派生情報、または Derivers が自動生成する知識カード。

```
Note {
  note_id     : string (PK, ULID)
  note_type   : "summary" | "reflection" | "faq" | "topic" | "highlight" | "audit"
  label       : "confirmed" | "estimated" | "hypothesis" | "unknown"
  title       : string
  body        : string (Markdown)
  source_events : string[]    // 根拠となる event_id リスト
  stream_id   : string?
  session_id  : string?
  created_at  : datetime
  updated_at  : datetime
  created_by  : "auto" | "human" | "<service-id>"
}
```

**NOTE 上書きルール**:
- `created_by = "human"` の NOTE は Deriver・外部サービスが更新・削除してはならない（人手編集を保護）。
- `created_by = "auto"` または `"<service-id>"` の NOTE は再生成・上書きの対象としてよい。
- `POST /notes` で既存 NOTE を更新する場合、`created_by = "human"` であれば `409 Conflict` を返す（詳細は §4.5 参照）。

### 3.3 `comment.ingested` payload の詳細

`context_refs` が Coral Chronicle の検索品質を決める重要フィールド。

```jsonc
{
  "type": "comment.ingested",
  "payload": {
    "platform": "youtube",
    "author_id": "<sha256 匿名化済み>",
    "role": "viewer",
    "message_text": "これ面白い！",
    "engagement": {
      "likes": 0,
      "amount_jpy": 0               // スーパーチャット等の金額（platform 共通フィールド）
    },
    "stream_offset_ms": 124500,     // 配信開始からの相対ミリ秒
    "platform_meta": {              // 任意: プラットフォーム固有情報（YouTube 例）
      "super_chat_type": null       // 例: "super_chat" | "super_sticker" | null
    },
    "context_refs": {
      "utterance_id": "<event_id>", // ±15 秒以内の utterance.final
      "scene_id": null,             // 将来: シーン境界
      "topic_id": null              // 将来: 話題クラスタ
    }
  }
}
```

**文脈リンクルール（Nautilus V2 が付与して発行）**:
- コメント受信時刻の前後 ±15 秒に存在する `utterance.final` を `utterance_id` にセット
- 複数マッチする場合は最も近いものを採用

---

## 4. REST API 設計

### 4.1 エンドポイント一覧

| Method | Path | 役割 | 呼び出し元 |
|--------|------|------|-----------|
| `POST` | `/events` | RAW イベント追記（補助入口: デバッグ/リプレイ/インポート） | 任意（正規経路は Event Bus） |
| `POST` | `/notes` | NOTE 作成・更新 | Nautilus V2, Derivers |
| `GET` | `/retrieve` | 意味検索（RAG 用） | Lab Lounge |
| `GET` | `/timeline` | 時系列抽出 | Nautilus V2 |
| `GET` | `/events/:event_id` | 単一イベント取得 | デバッグ |
| `GET` | `/notes/:note_id` | 単一 NOTE 取得 | Nautilus V2 |

### 4.2 `POST /events`
> **補助入口**。通常のイベント永続化は Event Bus 経由（L2/V2 が publish → C2 が subscribe して RAW append）で行う。本エンドポイントはデバッグ・リプレイ・インポート・ Bus 未使用時の疏通確認が目的であり、内部では Bus consumer と同じ `append_event()` を呼び出す。冪等性は `event_id` による重複排除で保護されるため、Bus 経由と共存しても二重計上は発生しない。
```
Request:
  Content-Type: application/json
  Body: Event Envelope v0.1 準拠 JSON

Response:
  201 Created  { "event_id": "<id>", "ingested_at": "<ts>" }
  409 Conflict { "error": "duplicate_event_id" }  ← 冪等（再送時）
  400 Bad Request                                  ← スキーマ検証失敗
```

### 4.3 `GET /retrieve`

Lab Lounge が RAG 用途で呼び出す。`budget_ms` を超えたら途中結果を返す。

```
Query params:
  q          : string     (必須) 検索クエリ
  k          : int        (任意, default=5) 上位 K 件
  budget_ms  : int        (任意, default=600) タイムアウト ms
  stream_id  : string     (任意) 検索対象を特定ストリームに絞る

Response:
  200 OK
  {
    "results": [
      {
        "event_id": "...",
        "type": "utterance.final",
        "ts": "...",
        "score": 0.87,
        "excerpt": "今日の天気を..."
      }
    ],
    "timed_out": false,
    "elapsed_ms": 210
  }
```

### 4.4 `GET /timeline`

Nautilus V2 が反省会・事後分析で使う時系列抽出。

```
Query params:
  stream_id  : string    (必須)
  t0         : datetime  (必須) 開始時刻 ISO 8601
  t1         : datetime  (必須) 終了時刻 ISO 8601
  types      : string[]  (任意) 絞り込む event type（カンマ区切り）

Response:
  200 OK
  {
    "events": [ /* RawEvent[] 時刻昇順 */ ],
    "total": 142
  }
```

### 4.5 `POST /notes`

NOTE を作成または更新する。`note_id` の有無と DB の存在確認で create/update を自動判定する。

```
Request:
  Content-Type: application/json
  Body:
    {
      "note_id"       : string?   // 省略時 → ULID を自動採番して CREATE
                                  // 指定時 → DB を検索し、存在すれば UPDATE / なければ CREATE
      "note_type"     : "summary" | "reflection" | "faq" | "topic" | "highlight" | "audit"  (必須)
      "label"         : "confirmed" | "estimated" | "hypothesis" | "unknown"              (必須)
      "title"         : string    (必須)
      "body"          : string    (必須, Markdown)
      "source_events" : string[]  (必須, 空配列可)  // 根拠 event_id リスト
      "stream_id"     : string?   // NOTE が属するストリーム
      "session_id"    : string?   // NOTE が属するセッション
      "created_by"    : "auto" | "human" | "<service-id>"  (必須)
    }
```

**create / update 判定ルール**:

| 条件 | 動作 |
|------|------|
| `note_id` 未指定 | ULID を採番して **CREATE** |
| `note_id` 指定 → DB に存在しない | 指定 ID でそのまま **CREATE** |
| `note_id` 指定 → DB に存在 かつ `created_by = "human"` | **409 Conflict**（更新禁止） |
| `note_id` 指定 → DB に存在 かつ `created_by ≠ "human"` | `updated_at` を更新して **UPDATE** |

```
Response:
  201 Created  { "note_id": "<id>", "created_at": "<ts>" }             ← CREATE 成功
  200 OK       { "note_id": "<id>", "updated_at": "<ts>" }             ← UPDATE 成功
  409 Conflict { "error": "human_note_protected", "note_id": "<id>" }  ← 上書き禁止
  400 Bad Request { "error": "<reason>" }                              ← スキーマ検証失敗 / 必須項目欠落
```

> `created_by = "human"` の NOTE を **置き換えたい** 場合は、`DELETE /notes/:note_id`（**v0.2 TBD**）で削除してから再作成する。v0.1 では更新禁止のみ実装する。

---

## 5. Derivers（非同期処理）

RAW に積まれたイベントを元に、NOTE や Index を非同期に生成するワーカー群。

```
  RAW store
      │
      ├──► Summary Deriver    ──► NOTE (type: "summary")
      │    （配信回や会話ターンのまとめ）
      │
      ├──► FAQ Deriver        ──► NOTE (type: "faq")
      │    （繰り返し質問を FAQ カード化）
      │
      ├──► Topic Deriver      ──► NOTE (type: "topic")
      │    （話題クラスタを生成・更新）   [将来]
      │
      └──► Embedding Deriver  ──► Index（ベクトル DB）
           （retrieve API の検索バックエンド）
```

**設計原則**:
- Derivers は RAW を読み取るだけで、RAW を更新・削除しない（一方向）。
- Deriver の出力（NOTE/Index）はいつでも RAW から再生成できる。
- `created_by = "human"` の NOTE は上書き・削除禁止。`created_by = "auto"` のみ再生成対象とする（§3.2 参照）。
- 実行タイミング: **TBD**（ingest ごとにトリガー vs 定期バッチ vs 手動）。

---

## 6. インデックス戦略

| 検索種別 | バックエンド | 用途 |
|---------|------------|------|
| 全文検索 | SQLite FTS5 / Meilisearch | キーワード検索、タイムライン絞り込み |
| ベクトル検索 | SQLite-vec / Chroma / Qdrant | RAG 用意味検索 |
| 時系列検索 | (stream_id, ts) 複合インデックス | timeline API |

> 初期実装は SQLite + SQLite-vec で始め、スケールで置き換える。SQLite / SQLite-vec 以外のバックエンド（Meilisearch / Chroma / Qdrant 等）は **Docker Compose で起動し、ローカルへの直接インストール禁止**（`system.md` § 5.6）。

---

## 7. 設定値・環境変数（案）

**非機密設定**（リポジトリへのコミット可）:

```
C2_DB_PATH=./data/c2.db            # SQLite ファイルパス（初期）
C2_VECTOR_DB=sqlite-vec             # ベクトル DB バックエンド
C2_EMBEDDING_MODEL=text-embedding-3-small  # v0.1: 外部 API 使用（将来ローカルモデルへ置換可能）
C2_DERIVER_MODE=async               # "async" | "batch" | "manual"
C2_DERIVER_BATCH_INTERVAL_S=60      # バッチモード時の実行間隔
C2_RETRIEVE_DEFAULT_K=5
C2_RETRIEVE_TIMEOUT_MS=600
C2_API_PORT=8100
```

**機密情報**（`.env` に記載・コミット禁止）:

```
OPENAI_API_KEY=sk-...              # Embedding API 認証（text-embedding-3-small 等）
C2_API_KEY=...                     # REST API 認証トークン（TBD: サービス間通信用）
MINIO_ROOT_USER=minioadmin         # MinIO 管理者ユーザー（開発用）
MINIO_ROOT_PASSWORD=...            # MinIO 管理者パスワード（開発用）
```

> **実行環境**: 本サービスの Python ビルドは `uv sync` + `.venv` で管理する。外部インフラ（Event Bus / DB / 検索エンジン）は Docker Compose で起動する（`system.md` § 5.6）。Embedding は v0.1 では外部 API（`C2_EMBEDDING_MODEL` で指定）を利用するため `OPENAI_API_KEY` が必要。将来ローカルモデルへの置換を想定した設計とする（`system.md` § 1 原則 6）。機密情報は `.env` で管理し、`.env.example` に変数名のみを記載してリポジトリに含める（`system.md` § 5.7）。

---

## 8. 未決事項 (TBD)

- DB 本番実装の選定（PostgreSQL / SQLite / DuckDB 等）― SQLite 以外は Docker Compose で管理（`system.md` § 5.6）
- ベクトル DB の選定（SQLite-vec / Chroma / Qdrant）― SQLite-vec 以外は Docker Compose で管理（`system.md` § 5.6）
- Derivers の実行タイミング戦略（ingest トリガー vs バッチ）
- NOTE の自動生成トリガー条件
- `author_id` の匿名化アルゴリズムとソルト管理
- RAW データ保持期間ポリシー（プラットフォーム規約準拠）
- 認証方式（Lab Lounge / Nautilus V2 からの API アクセス制御）
- `context_refs.scene_id` のシーン境界検出ロジック
