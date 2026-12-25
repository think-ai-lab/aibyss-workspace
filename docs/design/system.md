# システム全体設計

> v0.1 (2026-03-04) — 実装前の初版。

---

## 1. 設計原則

| # | 原則 | 根拠 |
|---|------|------|
| 1 | **正史は Coral Chronicle に一元化** | Lab Lounge / Nautilus V2 は読み書きを Coral Chronicle 経由にし、一次情報の重複を避ける |
| 2 | **Lab Lounge はレイテンシ優先・フォールバック必須** | ライブ中の沈黙はユーザー体験を破壊する |
| 3 | **イベントは append-only / 不変** | 後から再生・再計算できることが監査性の根拠 |
| 4 | **NOTE/Index は再生成可能** | モデル刷新・閾値変更で過去データを再利用できる |
| 5 | **モデレーションはヒューマンインザループ前提** | 誤爆より慎重さを優先し、説明責任を Coral Chronicle に記録 |
| 6 | **ローカル処理優先（LLM / Embedding 除く）** | VAD/STT/TTS はローカル優先で速度・安定性を確保。Embedding は v0.1 では外部 API を利用し、将来ローカルモデルへの置換が可能な設計とする |

---

## 2. サービス間インターフェース

### 2.1 非同期（Event Bus）

全サービス間の状態伝播は Event Bus 経由のイベントで行う。
スキーマは [`../../specs/event-envelope-0.1.schema.json`](../../specs/event-envelope-0.1.schema.json) に準拠。

**イベントの永続化経路（正規ルート）**: Lab Lounge / Nautilus V2 が Event Bus に publish し、Coral Chronicle が subscriber として受信して内部の `append_event()` で RAW store に append する。Coral Chronicle はイベントを「受け取る側」であり、L2/V2 が直接 Coral Chronicle を呼び出す必要はない。

**イベント発行元・購読先 マトリクス**

| イベント type | 発行元 | 購読先 | 備考 |
|-------------|--------|--------|------|
| `utterance.final` | Lab Lounge | Coral Chronicle, Nautilus V2 | ASR 結果の確定 |
| `llm.final` | Lab Lounge | Coral Chronicle, Nautilus V2 | LLM 応答の確定 |
| `tts.done` | Lab Lounge | Coral Chronicle, Nautilus V2 | TTS 完了（音声は out-of-band） |
| `metric.*` | Lab Lounge | Coral Chronicle | レイテンシ等の計測値（任意） |
| `hud.caption` | Nautilus V2 | Coral Chronicle | HUD 字幕の表示状態。Coral Chronicle が保存し HUD リプレイ・監査に使う |
| `highlight.created` | Nautilus V2 | Coral Chronicle | 注目コメントの記録 |
| `mod.action` | Nautilus V2 | Coral Chronicle | モデレーション操作の記録 |
| `comment.ingested` | Nautilus V2 | Coral Chronicle | コメント取り込み通知 |

### 2.2 同期 REST（Coral Chronicle 提供 API）

Coral Chronicle が提供する同期 API。**通常運用では L2/V2 が能動的に呼び出すのは GET 系（検索・取得）と `POST /notes` のみ**。`POST /events` はデバッグ・リプレイ・インポートなどのための補助入口であり、正規の永続化経路は §2.1 の Event Bus 経由となる。

> **Bus=状態伝播＋永続化、REST=問い合わせ／管理＋任意インポート** という役割分担を維持する。Bus と REST はどちらも内部で同じ `append_event()` を呼ぶため、二重計上は発生しない（`event_id` による重複排除で保護される）。

```
POST /events                          ← RAW イベント追記（補助入口: デバッグ/リプレイ/インポート用）
POST /notes                           ← NOTE 作成・更新（Nautilus V2 / Derivers が書き戻す）
                                         created_by="human" の NOTE は更新禁止（409 Conflict を返す）

GET  /retrieve?q=<query>&budget_ms=<n>  ← 意味検索（Lab Lounge の RAG 用）
GET  /timeline?stream_id=<id>&t0=<ts>&t1=<ts>  ← 時系列抽出（Nautilus V2 の反省会用）
GET  /events/<event_id>               ← 単一イベント取得
```

> **同期 API の設計詳細は [`coral-chronicle.md`](coral-chronicle.md) を参照。**

---

## 3. イベント型カタログ（v0.1）

### 3.1 `utterance.final`

Lab Lounge が STT 処理完了時に発行。

```jsonc
{
  "type": "utterance.final",
  "source": "lab-lounge",
  "payload": {
    "text": "今日の天気を教えて",        // ASR テキスト
    "confidence": 0.97,                  // 認識信頼度 0~1
    "lang": "ja-JP",                     // BCP-47
    "duration_ms": 1400,                 // 発話区間の長さ
    "words": [                           // 単語単位タイムスタンプ（任意）
      { "word": "今日", "start_ms": 0, "end_ms": 350 }
    ]
  }
}
```

### 3.2 `llm.final`

Lab Lounge が LLM 応答確定時に発行。

```jsonc
{
  "type": "llm.final",
  "source": "lab-lounge",
  "payload": {
    "text": "今日の東京は晴れです。",
    "speaker": "reimu",                  // 応答した AITuber 識別子
    "model": "gpt-4o-mini",
    "input_tokens": 42,
    "output_tokens": 28,
    "latency_ms": 980,
    "finish_reason": "stop",             // "stop" | "length" | "tool_call" | "error"
    "rag_used": false                    // RAG を実施したか
  }
}
```

### 3.3 `tts.done`

Lab Lounge が TTS 完了時に発行。音声データは out-of-band（URL 参照のみ）。

```jsonc
{
  "type": "tts.done",
  "source": "lab-lounge",
  "payload": {
    "text": "今日の東京は晴れです。",
    "speaker": "reimu",
    "voice": "ja-JP-NanamiNeural",
    "audio_url": "s3://aibyss-raw/audio/<session>/<event_id>.opus",
    "duration_ms": 2300,
    "format": "opus",
    "sample_rate": 24000
  }
}
```

### 3.4 `metric.*`

Lab Lounge が任意タイミングで発行する計測イベント。`type` は `metric.<target>` 形式。

```jsonc
{
  "type": "metric.latency",
  "source": "lab-lounge",
  "payload": {
    "stage": "stt" | "llm" | "tts" | "rag" | "pipeline",
    "duration_ms": 320,
    "ok": true
  }
}
```

### 3.5 `hud.caption`

Nautilus V2 が HUD 字幕更新時に発行。表示状態イベントとして Coral Chronicle に保存する。

> **v0.1 方針**: `tts.done` は本文・再生時間を持つが、表示位置・スタイル・字幕表示時間の正確な記録は `hud.caption` のみにあるため、HUD リプレイは `hud.caption` を優先する。

```jsonc
{
  "type": "hud.caption",
  "source": "nautilus-v2",
  "payload": {
    "text": "今日の東京は晴れです。",
    "display_ms": 4000,
    "position": "bottom-center",
    "style": {
      "font_size": 18,
      "background": "rgba(0,0,0,0.6)",
      "color": "#ffffff"
    }
  }
}
```

### 3.6 `highlight.created`

Nautilus V2 が注目コメントをピックアップした際に発行。

```jsonc
{
  "type": "highlight.created",
  "source": "nautilus-v2",
  "payload": {
    "comment_event_id": "<関連 comment.ingested の event_id>",
    "reason": "question" | "new_perspective" | "surge" | "other",
    "score": 0.85,
    "note": "視聴者から新しい切り口の質問"
  }
}
```

### 3.7 `mod.action`

Nautilus V2 がモデレーション操作を実行（または提案）した際に発行。

```jsonc
{
  "type": "mod.action",
  "source": "nautilus-v2",
  "payload": {
    "comment_event_id": "<対象コメントの event_id>",
    "action": "hide_hud" | "queue" | "auto_hide" | "delete" | "block",
    "reason": "spam" | "hate" | "off_topic" | "other",
    "confidence": 0.92,
    "approved_by": "human" | "auto",     // human = ヒューマンインザループ
    "evidence": "検出ルール名 or モデル出力の要約"
  }
}
```

### 3.8 `comment.ingested`

Nautilus V2 がプラットフォームからコメントを取り込んだ際に発行。

```jsonc
{
  "type": "comment.ingested",
  "source": "nautilus-v2",
  "payload": {
    "platform": "youtube" | "twitch" | "other",
    "author_id": "<匿名化済み ID>",
    "role": "viewer" | "member" | "moderator" | "owner",
    "message_text": "これ面白い！",
    "engagement": { "likes": 0, "amount_jpy": 0 },
    "stream_offset_ms": 124500,          // 配信開始からの相対時刻
    "platform_meta": null,               // 任意: プラットフォーム固有情報（詳細は coral-chronicle.md §3.3）
    "context_refs": {
      "utterance_id": "<直近 utterance.final の event_id>",
      "scene_id": null,                  // シーン境界（将来）
      "topic_id": null                   // 話題クラスタ（将来）
    }
  }
}
```

---

## 4. レイテンシ予算（暫定）

会話が沈黙しないための目安値。実測後に調整する。

| ステージ | 目標 | タイムアウト | フォールバック |
|---------|------|------------|--------------|
| VAD → STT | 500 ms | 2000 ms | STT 失敗 → スキップしターン継続 |
| STT → LLM（RAG あり） | 1500 ms | 3000 ms | RAG タイムアウト → RAG なしで LLM 呼び出し |
| STT → LLM（RAG なし） | 800 ms | 2000 ms | LLM エラー → フォールバック応答（定型文） |
| LLM → TTS | 500 ms | 1500 ms | TTS 失敗 → テキストのみ Coral Chronicle 保存、音声なし |
| Coral Chronicle retrieve（RAG） | 300 ms | 600 ms | タイムアウト → RAG スキップ |
| パイプライン全体 | 3000 ms | 6000 ms | 全体失敗 → 「ちょっと待って」等の定型応答 |

---

## 5. 横断的関心事

### 5.1 トレース・観測性

- 全イベントは `trace_id`（W3C Trace Context）を持つ。
- Lab Lounge・Coral Chronicle・Nautilus V2 は同一 `trace_id` を伝播し、分散トレーシングを可能にする。
- `metric.*` イベントを Coral Chronicle に蓄積し、パイプライン全体のレイテンシを可視化する。

### 5.2 プライバシー・データ保護

- `comment.ingested` の `author_id` は取り込み時に匿名化する（元 ID は Nautilus V2 内にのみ一時保持）。
- 音声データは `audio_url` による参照のみをイベントに持たせ、PCM/WAV 本体はオブジェクトストレージに分離する。
- **TBD**: RAW データの保持期間ポリシー（プラットフォーム規約準拠）。

### 5.3 認証・認可

- **TBD**: サービス間通信の認証方式（JWT / mTLS / API Key）。
- Event Bus の書き込み権は発行元サービス単位で制限する方針。

### 5.4 冪等性・重複処理

- `event_id` を主キーとして Coral Chronicle は重複 append を検知・無視できる設計にする。
- Lab Lounge のフォールバック再試行時は同一 `event_id` を再利用しない（新規 ID で再発行する）。
- **イベントの到着順（リプレイ・タイムライン・監査）**: Coral Chronicle が付与する `stream_idx` を正史順序とする。`seq` は各 publisher が `(session_id, source)` 内で採番する補助連番であり、L2/V2 が同じ `stream_id` に publish するため `seq` だけでは全体の順序を復元できない。

### 5.5 バージョニング

- Event Envelope スキーマは `ver` フィールドで管理。v0.x は breaking changes あり、v1.0 以降は後方互換維持予定。
- 各 payload の型定義は本ドキュメントが正とし、スキーマ (`specs/`) と同期を保つ。

### 5.6 実行環境・コンテナ方針

PC ローカル環境への直接インストールを防ぎ、環境の再現性と汚染防止を保証するための基本方針。

| コンポーネント | 方針 |
|--------------|------|
| **インフラ全般**（Event Bus / DB / 全文検索 / オブジェクトストレージ） | **Docker Compose で起動必須**。ローカルへの直接インストール禁止 |
| **Python サービス**（Coral Chronicle / Lab Lounge） | **`uv` + `.venv` 必須**。`uv sync` でロック済み環境を再現。グローバル `pip install` 禁止 |
| **Node.js / フロントエンド**（Nautilus V2 HUD） | **`pnpm` 利用**。グローバルインストール禁止（`pnpm install` でプロジェクトローカルに管理） |
| **STT / TTS / VAD**（マイク・音声デバイス依存） | ハードウェアアクセスが必要なため **例外としてローカル実行を許容**。ただし Python パッケージは `.venv` 内に閉じる |

**Docker Compose 管理対象（初期構成の目安）：**

| サービス | 用途 | 備考 |
|---------|------|------|
| Redis Streams または NATS | Event Bus | 選定 TBD |
| Meilisearch | 全文検索（SQLite FTS5 から移行時） | 初期は不要 |
| Chroma / Qdrant | ベクトル DB（SQLite-vec から移行時） | 初期は不要 |
| MinIO | オブジェクトストレージ（S3 互換・開発用） | 音声ファイル保存 |

SQLite / SQLite-vec はアプリ内に組み込まれるライブラリ＋ローカルファイルであり、「OS へ DB サーバを直接インストールする」行為には該当しないため v0.1 では許容する。一方、PostgreSQL・Meilisearch・Qdrant・Redis・NATS・MinIO など独立したサーバプロセスを必要とする外部サービスは **Docker Compose で起動必須**（OS への直接インストール禁止）。スケール対応で SQLite 以外のバックエンドへ移行する際は `docker-compose.yml` にサービスを追加する。

### 5.7 シークレット管理 / `.env` ファイル運用

API キーなどの機密情報をリポジトリに混入させないための共通ルール。

| ルール | 内容 |
|--------|------|
| **`.env` ファイルで管理** | API キー・パスワード・トークン類はすべて `.env` に記載する |
| **`.gitignore` に追加必須** | `.env` は各リポジトリの `.gitignore` に含め、コミット禁止 |
| **`.env.example` を必ず用意** | 必要なキー名の一覧を空値またはプレースホルダで記載し、リポジトリに含める |
| **Docker Compose との連携** | `docker-compose.yml` には平文で値を書かず、`env_file: .env` 経由で参照する |
| **サービス間通信の認証情報** | Lab Lounge / Nautilus V2 が Coral Chronicle REST API を呼ぶ際の API キーも `.env` で管理する |

**機密に該当する変数の例（各サービス § 7 も参照）：**

| 変数名（例） | 用途 |
|-------------|------|
| `OPENAI_API_KEY` | LLM / Embedding API 認証 |
| `ANTHROPIC_API_KEY` | LLM API 認証（Anthropic のモデルを使うキャラ） |
| `V2_PLATFORM_API_KEY` | YouTube / Twitch API 認証 |
| `C2_API_KEY` | Coral Chronicle REST API の認証トークン（TBD） |
| `MINIO_ROOT_PASSWORD` | MinIO 管理者パスワード（開発用） |

---

## 6. 未決事項 (TBD)

- Event Bus 実装の確定（Redis Streams / NATS / その他）― 確定後は Docker Compose に追加（§ 5.6）
- Coral Chronicle の同期 REST API フレームワーク・ DB 選定― SQLite-vec 以外の外部 DB は Docker Compose で管理（§ 5.6）
- Lab Lounge の LLM ルーター実装（LangGraph or custom）
- Nautilus V2 の HUD フロントエンド技術選定（OBS WebSocket v5 / Electron / Web 等）
- 音声ストレージのバケット構造・アクセス制御― 開発環境は MinIO（Docker Compose）で代替（§ 5.6）
- 3 AITuber の識別子仕様（`speaker` フィールドの値一覧）
