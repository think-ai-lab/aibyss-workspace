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
  q                  : string     (必須) 検索クエリ
  k                  : int        (任意, default=5) 上位 K 件
  budget_ms          : int        (任意, default=600) タイムアウト ms
  stream_id          : string     (任意) 検索対象を特定ストリームに絞る
  exclude_event_ids  : string     (任意) 除外する event_id のカンマ区切りリスト
                                   (L2 は現ターンの utterance.final.event_id を渡して
                                    ナルシシスティック RAG = 自己参照を防止する)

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

**検索対象 type の制約**: `utterance.final` と `llm.final` のみを検索対象とする。`tts.done` や `bubble.update` は意味的な会話内容を持たないため対象外。ただし検索結果の `links` を辿れば関連する全イベントに到達できる。

**実装方式のロードマップ** (§9 にも要約):

| バージョン | 実装 | 状態 | 特徴 |
|-----------|------|------|------|
| v0.1 (Block 4) | SQL `LIKE` 検索 (`json_extract(payload, '$.text') LIKE ?`) | **実装済み (fallback 専用)** | 派生データなし・キーワード一致のみ・embedding コストゼロ |
| **v0.2 (Sprint Axis C)** | `sqlite-vec` + **voyage-4-large** embedding (1024 次元) + 非同期 Embedding Deriver | **実装済み (2026-04-11)** | 意味検索・Matryoshka 対応・Voyage AI (Anthropic パートナー) |
| v0.3 (将来) | + FTS5 trigram tokenizer による CJK 全文検索 | 未着手 | 正確な固有名詞一致 |

v0.1 → v0.2 の移行時に `raw_events` スキーマは **一切変更されなかった** (§9 参照)。

**v0.2 実装概要**: `/retrieve` は以下の順序で動作する。
1. クエリ q を Voyage AI (`voyage-4-large`, `input_type="query"`) で 1024 次元ベクトル化
2. `raw_events_vec` 仮想テーブルに対する sqlite-vec の K-NN 検索 (`MATCH` 演算子)
3. 距離をスコアに変換 (`score = max(0.0, 1.0 - min(distance, 1.0))`) して新しい順ではなく類似度順に返す
4. 以下のいずれかの場合は **LIKE 検索へ自動 fallback** (fail-open 原則、L2 応答を 500 で止めない):
   - `VOYAGE_API_KEY` 未設定 / 認証失敗 (`VoyageAuthError`)
   - Voyage API 呼び出し失敗 (`VoyageEmbeddingError`、リトライ上限到達)
   - sqlite-vec 拡張がロードできない (`VecExtensionNotAvailable`)
   - semantic 検索が 0 件を返す (バックフィル未完了シナリオ)

レスポンスには `search_mode: "semantic" | "like"` が追加され、どちらの経路を通ったかクライアントが識別できる。

#### 4.3.1 `GET /retrieve/recent`

> v0.1 Phase 1.5 (Sprint Axis B Block 5) で新設。LIKE 検索の時系列リコール限界 (TD-1) を補完する。
> 2026-04-11 に stream_id を任意化してセッションまたぎメモリをサポート (Block 5 revision)。

Lab Lounge が「さっきの話」系の会話メモリ要求に対応するため呼び出す。直近 N 件を時系列で返す。**query 不要**。

```
Query params:
  stream_id          : string     (任意) 対象ストリーム ID
                                   - 指定時: そのストリーム内のみ (セッション内メモリ)
                                   - 未指定時: 全ストリーム横断 (セッションまたぎメモリ、Block 5 default)
  k                  : int        (任意, default=5, max=50) 上位 k 件
  exclude_event_ids  : string     (任意) 除外する event_id のカンマ区切りリスト
                                   (現ターンの utterance.final.event_id を渡して自己参照を防止)

Response:
  200 OK
  {
    "results": [
      {
        "event_id": "...",
        "type": "utterance.final",
        "ts": "...",
        "stream_id": "...",
        "score": 1.0,  // 時系列取得なので一律 1.0 (順序で recency を表現)
        "excerpt": "..."
      }
    ],
    "timed_out": false,
    "elapsed_ms": N
  }
```

**動作**:
- `type IN ('utterance.final', 'llm.final')` の行を対象とする
- `stream_id` 指定時: そのストリーム内に絞り、`stream_idx DESC` で上位 k 件返す (セッション内)
- `stream_id` 未指定時: 全ストリーム横断で、`ts DESC` で上位 k 件返す (セッションまたぎ)
- `query` は不要 (時系列ベース、発話内容との文字列一致に依存しない)
- 同一行のスコアは 1.0 固定 (recency は DESC 順序で表現済み)

**セッションまたぎの意義**:
L2 の run_loop が毎回新しい stream_id を発行する設計のため、新 run_loop の Turn 1 で「前回は何を話した?」に答えるには前セッション (別 stream_id) のデータも参照する必要がある。stream_id を任意化し、default を未指定 (global) とすることで、新しい run_loop セッションの冒頭から過去の会話を思い出せる。

**`/retrieve` との使い分け**:

| エンドポイント | 用途 | クエリ | 向いているシナリオ |
|-------------|------|-------|----------------|
| `/retrieve` | 意味 / キーワード検索 | 必須 (`q`) | 「ラボ紹介について」「ミミについて」 |
| `/retrieve/recent` | 時系列リコール | 不要 | 「さっきの話」「前のターン」「直前の発話」 |

L2 は CompositeRetriever で両方を並行呼び出しし、スコア正規化してマージする。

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
| ベクトル検索 | sqlite-vec + **voyage-4-large** / Chroma / Qdrant | RAG 用意味検索 |
| 時系列検索 | (stream_id, ts) 複合インデックス | timeline API |

> 初期実装は SQLite + sqlite-vec + voyage-4-large で始め、スケールで置き換える。sqlite-vec 以外のバックエンド（Meilisearch / Chroma / Qdrant 等）は **Docker Compose で起動し、ローカルへの直接インストール禁止**（`system.md` § 5.6）。

**段階的導入** (§9 RAG 実装ロードマップ参照):
- **v0.1 (Block 4)** ✅: `GET /retrieve` を `LIKE` ベースで実装。派生データなし。embedding/vector index 未導入
- **v0.2 (Sprint Axis C)** ✅: sqlite-vec 仮想テーブル + voyage-4-large (1024 次元) の embedding を `embeddings` 独立テーブルに保存。非同期 Embedding Deriver 追加。失敗時は LIKE fallback (fail-open)
- **v0.3 (将来)**: FTS5 + trigram tokenizer で CJK 全文検索を追加

---

## 7. 設定値・環境変数（実装済み）

**非機密設定**（リポジトリへのコミット可、default 値あり）:

```bash
C2_DB_PATH=./data/c2.db               # SQLite ファイルパス
C2_API_PORT=8100                      # REST API ポート

# Sprint Axis C (v0.2) 実装済み
C2_EMBEDDING_MODEL=voyage-4-large     # Voyage モデル名
C2_EMBEDDING_DIM=                     # 明示上書き (省略時は KNOWN_MODEL_DIMS から自動)
C2_EMBED_TIMEOUT_S=30                 # Voyage API 1 リクエストのタイムアウト秒
C2_EMBED_RETRY_MAX=3                  # Voyage API リトライ回数 (1s→2s→4s)
C2_EMBED_ENABLED=true                 # Embedding Deriver を起動するか
C2_EMBED_BATCH_SIZE=8                 # Deriver の 1 バッチ最大件数
C2_EMBED_BATCH_WAIT_MS=500            # Deriver バッチ満杯待ちタイムアウト ms
C2_EMBED_QUEUE_MAX=1000               # Deriver キューの上限
```

**既知 Voyage モデル → 次元** (`db.py` の `KNOWN_MODEL_DIMS` と同期):

| モデル | 次元 | 備考 |
|-------|-----:|------|
| `voyage-4-large` | 1024 | Sprint Axis C default |
| `voyage-3-large` | 1024 | Matryoshka 対応 |
| `voyage-3` | 1024 | |
| `voyage-3-lite` | 512 | 軽量モデル |
| `voyage-2` | 1024 | |
| `voyage-large-2` | 1536 | 汎用 |
| `voyage-code-2` | 1536 | コード特化 |
| `voyage-multilingual-2` | 1024 | 多言語 |

未知モデル指定時は default 1024 + `WARNING` ログ。`C2_EMBEDDING_DIM` で強制上書き可能。

**機密情報**（`.env` に記載・コミット禁止）:

```
VOYAGE_API_KEY=pa-...              # Voyage AI Embedding API キー (v0.2 以降必須)
C2_API_KEY=...                     # REST API 認証トークン（TBD: サービス間通信用）
MINIO_ROOT_USER=minioadmin         # MinIO 管理者ユーザー（開発用）
MINIO_ROOT_PASSWORD=...            # MinIO 管理者パスワード（開発用）
```

> **実行環境**: 本サービスの Python ビルドは `uv sync` + `.venv` で管理する。外部インフラ（Event Bus / DB / 検索エンジン）は Docker Compose で起動する（`system.md` § 5.6）。Embedding は v0.2 以降 Voyage AI の `voyage-4-large` を外部 API 経由で利用するため `VOYAGE_API_KEY` が必要。200M tokens/月の無料枠があるため Think-AI Lab 規模では実質無料運用可能。将来 `voyage-4-nano` (open-weight, HuggingFace 配布) のセルフホストへの置換を想定した設計とする（`system.md` § 1 原則 6）。機密情報は `.env` で管理し、`.env.example` に変数名のみを記載してリポジトリに含める（`system.md` § 5.7）。

> **v0.1 (Block 4) での実装**: `GET /retrieve` は LIKE 検索で実装するため、embedding 関連の環境変数および `VOYAGE_API_KEY` はまだ不要。v0.2 で sqlite-vec を導入する際に追加する。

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

---

## 9. RAG 実装ロードマップと再生成可能性

> v0.1 (Sprint Axis B Block 4) で新設。本章は検索バックエンドの進化方針と、派生データの**再生成可能性の不変条件**を規定する。

### 9.1 設計原則: Layer 分離の厳格運用

§2 で述べた Layer 1 (RAW) / Layer 2 (Derived) 分離を RAG 実装において厳格に守る:

| Layer | 内容 | 可変性 | 永続性 |
|-------|------|--------|--------|
| **Layer 1 (正史)** | `raw_events` テーブル | **append-only / 不変** | **永続** (唯一の真実源) |
| **Layer 2 (派生)** | `embeddings` / `raw_events_vec` / NOTE / Index | **再生成可能** | いつでも Layer 1 から再構築できる |

**原則**: Layer 2 のあらゆる派生データ (embedding、vector index、FTS index、NOTE 要約) は、Layer 1 の `raw_events` から**いつでも完全に再生成可能**でなければならない。embedding モデルの変更・ベクトル DB の乗り換え・インデックス破損・スキーマ変更が発生しても、`raw_events` だけ無事なら復旧できる。

### 9.2 段階的実装計画

| Phase | Sprint | 実装 | Layer 2 の状態 |
|-------|--------|------|---------------|
| **Phase 1** ✅ | Axis B Block 4 | `GET /retrieve` を LIKE 検索で実装 (`json_extract(payload, '$.text') LIKE ?`) | **空** — 派生データなし |
| **Phase 1.5** ✅ | Axis B Block 5 | `GET /retrieve/recent` (stream_id 単位の時系列リコール) + `exclude_event_ids` (ナルシシスティック RAG 防止) | **空** — 派生データなし、raw_events の直接読取のみ |
| **Phase 2** ✅ | Axis C (2026-04-11) | sqlite-vec + voyage-4-large + 非同期 Embedding Deriver + `scripts/reindex.py` | `embeddings` + `raw_events_vec` (2 段階派生) |
| Phase 3 | 将来 | NOTE 自動生成 Deriver / topic clustering / summary NOTE | + NOTE テーブル |
| Phase 4 | 将来 | FTS5 trigram tokenizer による CJK 全文検索 | + `raw_events_fts` 仮想テーブル |

### 9.3 Phase 1 (v0.1) 設計: LIKE 検索

**動機**: HTTP クライアント統合構造 (L2 `C2Retriever` → C2 `/retrieve`) を先に確立する。embedding 付き意味検索は sqlite-vec + Deriver を伴うため規模大。

**実装**:
```sql
SELECT event_id, type, ts, stream_id,
       json_extract(payload, '$.text') AS excerpt
FROM raw_events
WHERE type IN ('utterance.final', 'llm.final')
  AND json_extract(payload, '$.text') LIKE '%' || :q || '%'
  [AND stream_id = :stream_id]
ORDER BY stream_idx DESC
LIMIT :k
```

- スコアは LIKE の性質上 `1.0` 固定 (一致したものは全て同率)
- 検索対象は `utterance.final` (ユーザー発話) と `llm.final` (キャラクター応答) のみ
- 派生データを一切作らない → 再生成すべき状態が存在しない

### 9.3.1 Phase 1.5 (v0.1 Block 5) 設計: `/retrieve/recent` + `exclude_event_ids`

**動機**: Phase 1 の LIKE 検索では、「さっきの話」のような時系列リコールが実現できないことが Phase 5 実機検証で判明した (Block 4 TD-1)。query と過去発話の文字列一致がないためだ。v0.2 の sqlite-vec まで待たずに、Phase 1 の `raw_events` 直接読取だけで会話メモリを提供する暫定的なエンドポイント。

**新規エンドポイント**: `GET /retrieve/recent` (§4.3.1 参照)
```sql
SELECT event_id, type, ts, stream_id, stream_idx,
       json_extract(payload, '$.text') AS excerpt
FROM raw_events
WHERE type IN ('utterance.final', 'llm.final')
  AND stream_id = :stream_id
  [AND event_id NOT IN (:exclude_event_ids)]
ORDER BY stream_idx DESC
LIMIT :k
```

- 既存 `/retrieve` には `exclude_event_ids` パラメータを追加 (ナルシシスティック RAG 防止)
- 派生データを一切作らない → 再生成可能性不変条件を維持
- L2 は `CompositeRetriever` で `/retrieve` (LIKE) と `/retrieve/recent` (時系列) を並行呼び出しし、スコア正規化してマージする
- v0.2 で sqlite-vec が入っても、`/retrieve/recent` は時系列 API として並存する (用途が直交するため)

**L2 側の対応**:
- 新クラス `RecentC2Retriever` (retriever.py) を追加、stream_id をコンストラクタで受け取り、query を無視して直近 N 件を返す
- `_build_retriever_from_env` で `L2_USE_C2_RECENT=true` (default) のとき自動組込み
- `_retrieval_node` と `_run_pipeline_legacy` で stream_id と exclude_event_ids (現ターンの utterance_id) を渡す
- primary C2 のみに接続する (readonly C2 は別 stream のため対象外)

**ナルシシスティック RAG 防止**:
L2 は utterance.final を publish した後すぐに C2 の `/retrieve` を叩くため、LIKE が自身の発話 (payload.text が query と同一) にヒットしてしまう。`exclude_event_ids` パラメータに現ターンの utterance.final.event_id を渡すことで SQL 側で `NOT IN` 除外される。

### 9.4 Phase 2 (v0.2) 設計: sqlite-vec + voyage-4-large ✅ 実装済み (Sprint Axis C, 2026-04-11)

**動機**: 意味検索により、ユーザーが「この前の○○の話」と曖昧に尋ねても関連発話を取得できる (パターン 3)。Phase 5 実機検証で LIKE 検索の文字列一致限界が明確になったため、本スプリントで sqlite-vec + voyage-4-large + 非同期 Embedding Deriver を実装に移した。

**実装成果**:
- `raw_events` スキーマは変更なし (Layer 分離の厳格運用を遵守)
- L2 側は 1 行も変更なし (`C2Retriever` は HTTP 契約のみ使うため)
- Python sqlite3 (3.50.4) + `aiosqlite` + `sqlite-vec 0.1.9` + `numpy 2.x` で Windows / macOS / Linux 動作確認
- C2 テスト: 106 passed (+53 件、うち Sprint Axis C で追加したのは ~29 件)

#### 9.4.1 派生テーブル構造

`raw_events` はそのままに、2 つの派生テーブルを追加する:

**(a) `embeddings` テーブル (中間派生)**
```sql
CREATE TABLE embeddings (
    event_id     TEXT NOT NULL,
    model        TEXT NOT NULL,      -- 'voyage-4-large', 'voyage-4-nano' 等
    dim          INTEGER NOT NULL,   -- 1024 (default), 256/512/2048 (Matryoshka)
    vector       BLOB NOT NULL,      -- float32 numpy .tobytes()
    embedded_at  TEXT NOT NULL,      -- ISO 8601 UTC
    PRIMARY KEY (event_id, model),   -- 複数モデル併存を許可
    FOREIGN KEY (event_id) REFERENCES raw_events(event_id)
);
CREATE INDEX idx_embeddings_model ON embeddings(model);
```

**(b) `raw_events_vec` 仮想テーブル (sqlite-vec 最終派生)**
```sql
CREATE VIRTUAL TABLE raw_events_vec USING vec0(
    event_id TEXT PRIMARY KEY,
    embedding float[1024]
);
```
`raw_events_vec` は `embeddings` テーブルの特定 model 行から生成される。破損したら `embeddings` から drop & rebuild 可能。

#### 9.4.2 複合主キー `(event_id, model)` の意義

同一 event_id に対して複数の embedding モデルが**並行存在**できる。これにより:
- **A/B テスト**: v0.2 → v0.3 でモデルを変更する際、旧モデルと新モデルの retrieve 結果を同時に比較できる
- **段階的移行**: 新モデルで全件 embed 済んでから config を切り替える。失敗時は config を戻すだけで旧モデルが即座に生きる
- **複数言語モデル共存**: 将来的に日本語特化モデルと汎用モデルを場面で使い分ける可能性

#### 9.4.3 Embedding Deriver の役割

**ストリーミング処理** (C2 lifespan の background task として起動):
- `src/coral_chronicle/embedder.py` の `deriver_loop()` が C2 lifespan から `asyncio.create_task()` で起動される
- モジュールレベルの `asyncio.Queue[str]` (`get_queue()`) で event_id を受信
- Consumer (`bus.py._process_message`) が `append_event` で `inserted=True` になった直後に `enqueue_for_embedding(event_id, event_type)` を呼ぶ
- `enqueue_for_embedding` は `utterance.final` / `llm.final` 以外を filter で落とす (`SEARCHABLE_EVENT_TYPES` を使用)
- Deriver は `_drain_batch` で最大 `C2_EMBED_BATCH_SIZE` 件 (default 8) または `C2_EMBED_BATCH_WAIT_MS` (default 500 ms) まで待ってバッチ化
- 失敗時 (Voyage 認証エラー / API エラー / DB 書き込みエラー) は次のバッチに進む (個別リトライなし、`scripts/reindex.py` で後から再生成可能)

**fail-open 設計**:
- `enqueue_for_embedding` でキューが満杯 (`C2_EMBED_QUEUE_MAX`, default 1000) のときは警告ログを出して握り潰す (consumer の XACK を止めない)
- Consumer の enqueue 呼び出し自体が例外を投げても XACK は必ず通る (bus.py の `except Exception` で保護)
- Deriver が処理途中でクラッシュしてもキューだけ失う (`raw_events` は無事) → `reindex.py` で復旧

**バルク再構築**:
- `scripts/reindex.py` が同じ `insert_embedding` 関数をバッチで呼ぶ (下記参照)

#### 9.4.4 `scripts/reindex.py` CLI 仕様 ✅ 実装済み

```
Usage:
  # 未処理 event のみ埋め込み (default)
  uv run python -m scripts.reindex

  # バッチサイズ指定
  uv run python -m scripts.reindex --batch-size 16

  # モデル指定 (env C2_EMBEDDING_MODEL を上書き)
  uv run python -m scripts.reindex --model voyage-4-large

  # 既存 embeddings を上書き再生成
  uv run python -m scripts.reindex --force

  # 特定日以降のみ
  uv run python -m scripts.reindex --since 2026-04-01
```

**動作**:
1. DB 初期化 (`init_db`) と sqlite-vec 拡張ロードを事前検証 (失敗したら exit code 2 で終了)
2. `raw_events` から `utterance.final` / `llm.final` かつ `payload.text` が空でない行を keyset pagination (`ts ASC, event_id ASC`) でバッチ取得
3. `--force` でなければ、`embeddings` に既に `(event_id, model)` 行がある event は SQL で除外
4. `embed_batch_voyage` で Voyage API を呼び出し (内部で 3 回リトライ + 指数バックオフ)
5. 各 event について `insert_embedding` で `embeddings` + `raw_events_vec` に INSERT OR REPLACE
6. バッチ毎に進捗 (`stored/failed/elapsed`) を print
7. 認証エラー (`VoyageAuthError`) は致命的で即終了 (exit code 1)、通常エラーは次バッチに進む

**非対応機能** (今回スコープ外):
- `--types` による type 指定 (現状は `SEARCHABLE_EVENT_TYPES` 固定)
- `--dim` Matryoshka 次元切替の CLI フラグ (env `C2_EMBEDDING_DIM` で代替可能)

#### 9.4.5 モデル切替の実運用フロー (.env 編集のみで完結)

Sprint Axis C の当初実装では `EMBEDDING_DIM = 1024` を `db.py` にハードコードしていたが、Follow-up で `.env` 編集だけでモデル切替できるよう動的化した。

**1. db.py の動的解決**

```python
DEFAULT_EMBEDDING_MODEL = "voyage-4-large"
DEFAULT_EMBEDDING_DIM = 1024
KNOWN_MODEL_DIMS: dict[str, int] = { "voyage-4-large": 1024, "voyage-3-lite": 512, ... }

def get_embedding_model() -> str:
    return os.environ.get("C2_EMBEDDING_MODEL", DEFAULT_EMBEDDING_MODEL).strip() or DEFAULT_EMBEDDING_MODEL

def get_embedding_dim() -> int:
    # 1) env C2_EMBEDDING_DIM 明示 → 採用
    # 2) env C2_EMBEDDING_MODEL が KNOWN_MODEL_DIMS にある → マッピング
    # 3) 未知 → DEFAULT_EMBEDDING_DIM (1024) + WARNING
```

`insert_embedding` / `search_events_semantic` / `init_db` の `raw_events_vec` 作成はすべて `get_embedding_dim()` を呼び出すため、env 変更が C2 再起動で即反映される。

**2. `raw_events_vec` の自動リビルド**

`init_db()` は起動時に `sqlite_master` から既存 `raw_events_vec` の `CREATE VIRTUAL TABLE` SQL を読み、正規表現で `FLOAT[N]` の N を抽出する (`_detect_existing_vec_dim(db)`)。現在の `get_embedding_dim()` と比較して:

- **一致** → `CREATE VIRTUAL TABLE IF NOT EXISTS` 経由で no-op
- **不一致** → `WARNING` ログ付きで `DROP TABLE raw_events_vec` → 新次元で再作成

`embeddings` テーブルは一切触らない。複合主キー `(event_id, model)` のおかげで旧モデルのベクトルは残り、将来の比較や rollback に使える (再度旧モデルに戻せば `reindex.py --force` なしで利用再開できる)。

**3. モデル変更時の実運用手順**

```powershell
# 1) .env 編集 (例: voyage-4-large 1024 → voyage-3-lite 512)
# C2_EMBEDDING_MODEL=voyage-3-lite

# 2) C2 再起動
.\scripts\run_dev.ps1
# 起動ログ:
#   Embedding 設定: model=voyage-3-lite dim=512
#   raw_events_vec dim 不一致: existing=1024 configured=512 → DROP + CREATE で再構築します
#   sqlite-vec 拡張ロード完了、raw_events_vec テーブル作成済 (dim=512)

# 3) 既存 raw_events を新モデルで再生成
uv run python -m scripts.reindex
# reindex は insert_embedding 経由で現在の get_embedding_model() / get_embedding_dim() を使うため
# .env 編集がそのまま反映される
```

ステップ 3 の reindex が完了するまでの期間は、`raw_events_vec` が空 (新次元) のため semantic 検索は 0 件を返し、`/retrieve` は LIKE fallback に自動降格する (fail-open)。その間 L2 の応答は継続する。

**4. リスクと緩和**

- **未知モデル + 次元未指定**: `get_embedding_dim()` が `WARNING` を出して 1024 にフォールバック。起動時の "Embedding 設定: ..." ログを見れば運用者が気づける。
- **Voyage API が返す次元と設定次元の不一致**: `insert_embedding` が長さ検証で即 `ValueError`、Deriver ログに明示されバッチは skip される (Deriver は次バッチへ進み停止しない)。
- **dim 変更後の旧データ不可視化**: `reindex.py` 実行までは過去イベントが semantic 検索で hit しないが、LIKE fallback が効いているため L2 応答は止まらない。

### 9.5 モデル差し替えシナリオ

将来、`voyage-4-large` → `voyage-4-nano` (セルフホスト) や別モデルに切り替える場合:

```
1. C2 停止不要: 新モデルで並行 embed する
   uv run python -m coral_chronicle.reindex --model voyage-4-nano --batch-size 128

2. /retrieve が返す結果を両モデルで比較検証 (A/B テスト)
   ※ API レベルで model を指定可能にしてもよい (v0.3 TBD)

3. 問題なければ config 更新: C2_EMBEDDING_MODEL=voyage-4-nano

4. raw_events_vec 仮想テーブルを新モデル基準で rebuild

5. (任意) 旧モデルの embedding を削除
   DELETE FROM embeddings WHERE model='voyage-4-large'

6. Lab Lounge 側は完全に無変更 (C2Retriever は HTTP クライアントであり embedding/vector の知識を持たない)
```

**raw_events は 1 行たりとも触られない** ため、この操作で会話履歴が失われるリスクはゼロ。embeddings テーブルは複合主キー `(event_id, model)` により複数モデル並行保持が可能で、段階的移行が安全。失敗時は config を戻すだけで元のモデルが生きている。

### 9.6 破損復旧手順

| 破損対象 | 復旧方法 |
|---------|---------|
| `raw_events_vec` (仮想テーブル) | `DROP VIRTUAL TABLE` → 再作成 → `embeddings` テーブルからデータを流し込む |
| `embeddings` テーブル全体 | `DELETE FROM embeddings` → `reindex.py --force` で全件再生成 |
| 特定モデルの embeddings | `DELETE FROM embeddings WHERE model=?` → `reindex.py --model ? --force` |
| `raw_events` 自体 | **復旧不能** (Layer 1 は真実源) — Redis Streams ログから再生できれば例外的に復元可能、なければデータ損失 |

**結論**: `raw_events` だけが真のバックアップ対象。それ以外はすべて再生成可能。運用上は `raw_events` のみ定期バックアップすればよい。

### 9.7 Lab Lounge との責務分離

L2 側の `C2Retriever` は**純粋な HTTP クライアント**として設計する (詳細は `docs/design/lab-lounge-retriever.md` を参照):

- L2 は embedding モデル名・vector DB 種別・インデックス構造を**一切知らない**
- C2 が内部で LIKE → sqlite-vec → 将来の pgvector へ切り替えても、L2 の `C2Retriever` は無変更
- C2 側のモデル差し替え・再インデックス・バックエンド変更が L2 の運用に影響しない

この責務分離により、L2 を再デプロイせずに C2 だけで RAG の改善サイクルを回せる。
