# Coral Chronicle（C2）— 歴史書

## 役割・責務

Coral Chronicle（C2）は、会話の出来事を **書き足すだけで残す「正史」**。キャラクターへの呼びかけと、その返事を残し、あとから時刻順に読んだり、意味で探したりできる。キャラクターが前の会話を思い出せるのは、C2 があるため。ルカが、だれも呼ばずに話したことは、C2 には残らない。

- **正規の書き込み経路**: Redis Streams 経由（L2/V2 が XADD → C2 が Consumer として受信）
- **原則**: イベントは不変（append-only）。過去データを修正しない。
- **重複排除**: `event_id`（UUID）を主キーとして重複 append を無視する

## RAW Store（正史）

- 受け取ったイベントを、すべて、受け取った順に append-only で保存
- C2 が自動付与する `stream_idx` が、配信（`stream_id`）ごとの正史の順序を決める
- `stream_idx` は L2/V2 が付与しない（C2 の専権事項）
- イベント型: utterance.final / llm.final / tts.done / hud.caption / bubble.update / character.status.update など

## 記憶を探すしくみ（意味検索）

C2 は、会話の文を Voyage AI の埋め込み（文の意味を数の並びにしたもの）に変えて、SQLite に入れておく。キャラクターが「前に話した、あの件」のように探すと、言葉が同じでなくても、意味の近い会話を見つけられる。埋め込みが使えないときは、文字の一致で探す。直前の会話を、時刻順に取り出すこともできる。

## REST API

| エンドポイント | 用途 |
|-------------|------|
| `GET /timeline?stream_id=<id>` | 時系列イベント取得 |
| `GET /retrieve?q=<query>&budget_ms=<n>` | 意味検索（L2 が、前の会話を思い出すときに使う） |
| `GET /retrieve/recent` | 直前の会話を、時刻順に取り出す |
| `GET /health` | 記録を続けられているかの確認 |
| `POST /events` | 補助入口（デバッグ/リプレイ用のみ。正規経路は Redis XADD） |

## タイムライン API

```
GET /timeline?stream_id=<stream_id>
```

レスポンス例:

```json
{
  "events": [
    {"type": "utterance.final", "stream_idx": 0, "...": "..."},
    {"type": "llm.final",       "stream_idx": 1, "...": "..."},
    {"type": "tts.done",        "stream_idx": 2, "...": "..."},
    {"type": "hud.caption",     "stream_idx": 3, "...": "..."}
  ],
  "total": 4
}
```

## Consumer（Redis Streams 購読）

- Consumer Group 名: `cg-c2`
- 購読する Stream: `aibyss:events`（開発のときは `aibyss:events-dev`）
- 起動時に BUSYGROUP エラーを握り潰す（Consumer Group が既存でも問題なし）
- 処理成功後にのみ XACK する（Guardrail G-5）。保存に失敗した分は、読み直して保存し直す
- Redis が一時的に切れても、つながり直したら続きから読む

## 技術スタック

| 要素 | 技術 |
|------|------|
| 言語 | Python 3.11+ / uv |
| Web フレームワーク | FastAPI |
| データベース | SQLite + sqlite-vec（意味検索） |
| 埋め込み | Voyage AI |
| Event Bus 購読 | Redis Streams Consumer Group |

## まだ無いもの（これから作る）

- NOTE（記録から作る要約、分析、メモ）。RAW に要約を混ぜず、分けて置く設計だけがある（Guardrail G-8）
- 配信 1 回分のハイライトを自動で選ぶ仕組み
