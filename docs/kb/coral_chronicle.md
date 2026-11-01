# Coral Chronicle（C2）— 歴史書

## 役割・責務

AITuber 配信のすべてのイベントを **append-only で永続化する「正史」**。
過去の配信を再生・検索・監査できる基盤であり、派生データ（NOTE）の生成・管理も担う。

- **正規の書き込み経路**: Redis Streams 経由（L2/V2 が XADD → C2 が Consumer として受信）
- **原則**: イベントは不変（append-only）。過去データを修正しない。
- **重複排除**: `event_id`（UUID）を主キーとして重複 append を無視する

## 二層データ構造

### RAW Store（正史）

- すべてのイベントを受信した順番に append-only で保存
- C2 が自動付与する `stream_idx` が全体の正史順序を決める
- `stream_idx` は L2/V2 が付与しない（C2 の専権事項）
- イベント型: utterance.final / llm.final / tts.done / hud.caption / comment.ingested など

### NOTE（派生）

- RAW から派生した要約・分析・メモ。`POST /notes` で書き込む。
- `created_by="human"` の NOTE は更新禁止（409 Conflict）
- Nautilus V2（V2）や Derivers（将来）が NOTE を生成する
- RAW に物語要約を混ぜない。要約は NOTE へ分離する原則（Guardrail G-8）

## REST API

| エンドポイント | 用途 |
|-------------|------|
| `GET /timeline?stream_id=<id>` | 時系列イベント取得（V2 の反省会用） |
| `GET /retrieve?q=<query>&budget_ms=<n>` | 意味検索（L2 の RAG 用、将来実装） |
| `GET /events/<event_id>` | 単一イベント取得 |
| `POST /notes` | NOTE 作成・更新 |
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
- 購読する Stream: `aibyss:events`
- 起動時に BUSYGROUP エラーを握り潰す（Consumer Group が既存でも問題なし）
- 処理成功後にのみ XACK する（Guardrail G-5）

## 技術スタック

| 要素 | 技術 |
|------|------|
| 言語 | Python 3.11+ / uv |
| Web フレームワーク | FastAPI |
| データベース | SQLite（将来 SQLite-vec → ベクトル検索対応予定） |
| Event Bus 購読 | Redis Streams Consumer Group |

## 起動方法

```bash
cd aibyss-coral-chronicle
uv run uvicorn coral_chronicle.main:app --host 127.0.0.1 --port 8100
```

起動ログに以下が出れば Consumer 準備完了:

```
INFO  coral_chronicle.bus  Consumer Group 'cg-c2' を確認/作成しました
```

## 将来の拡張予定

- `GET /retrieve` の意味検索 API（embedding / vector index 実装）
- NOTE 生成 Deriver（自動要約・ハイライト抽出）
- C2 ネイティブ embedding / index 管理（現スプリントでは L2 ローカル RAG で代替）
