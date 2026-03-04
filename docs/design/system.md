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
| 6 | **ローカル処理優先（LLM 除く）** | VAD/STT/TTS/Embedding はローカル実行で速度・安定性を確保 |

---

## 2. サービス間インターフェース

### 2.1 非同期（Event Bus）

全サービス間の状態伝播は Event Bus 経由のイベントで行う。
スキーマは [`../../specs/event-envelope-0.1.schema.json`](../../specs/event-envelope-0.1.schema.json) に準拠。

**イベント発行元・購読先 マトリクス**

| イベント type | 発行元 | 購読先 | 備考 |
|-------------|--------|--------|------|
| `utterance.final` | Lab Lounge | Coral Chronicle, Nautilus V2 | ASR 結果の確定 |
| `llm.final` | Lab Lounge | Coral Chronicle, Nautilus V2 | LLM 応答の確定 |
| `tts.done` | Lab Lounge | Coral Chronicle, Nautilus V2 | TTS 完了（音声は out-of-band） |
| `metric.*` | Lab Lounge | Coral Chronicle | レイテンシ等の計測値（任意） |
| `hud.caption` | Nautilus V2 | — | HUD 字幕の表示指示（自己完結） |
| `highlight.created` | Nautilus V2 | Coral Chronicle | 注目コメントの記録 |
| `mod.action` | Nautilus V2 | Coral Chronicle | モデレーション操作の記録 |
| `comment.ingested` | Nautilus V2 | Coral Chronicle | コメント取り込み通知 |

### 2.2 同期 REST（Coral Chronicle 提供 API）

Lab Lounge・Nautilus V2 が Coral Chronicle に同期問い合わせする最小 API セット。

```
POST /events                          ← RAW イベント追記（Lab Lounge / Nautilus V2 共通）
POST /notes                           ← NOTE 作成・更新（Nautilus V2 が分析結果を書き戻す）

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

Nautilus V2 が HUD 字幕更新時に発行。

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

### 5.5 バージョニング

- Event Envelope スキーマは `ver` フィールドで管理。v0.x は breaking changes あり、v1.0 以降は後方互換維持予定。
- 各 payload の型定義は本ドキュメントが正とし、スキーマ (`specs/`) と同期を保つ。

---

## 6. 未決事項 (TBD)

- Event Bus 実装の確定（Redis Streams / NATS / その他）
- Coral Chronicle の同期 REST API フレームワーク・ DB 選定
- Lab Lounge の LLM ルーター実装（LangGraph or custom）
- Nautilus V2 の HUD フロントエンド技術選定（OBS WebSocket v5 / Electron / Web 等）
- 音声ストレージのバケット構造・アクセス制御
- 3 AITuber の識別子仕様（`speaker` フィールドの値一覧）
