# Nautilus V2（V2）— 操舵輪

## 役割・責務

配信画面の **HUD（ヘッドアップディスプレイ）字幕表示**と**コメント潮流可視化**を担う。
視聴者のコメントを取り込み、モデレーションを行いながら、配信体験を演出する。

- **HUD 字幕**: LLM の応答テキストを配信画面にリアルタイム表示
- **コメント取り込み**: YouTube のコメントを `comment.ingested` として発行
- **モデレーション**: スパム・ヘイトコメント等を検出し、段階的に制御
- **イベント発行**: `hud.caption` / `comment.ingested` / `highlight.created` / `mod.action` を Redis Streams に XADD

## イベント発行

| イベント | トリガー | 内容 |
|---------|---------|------|
| `hud.caption` | `tts.done` 受信時 | HUD 字幕の表示状態を記録 |
| `comment.ingested` | プラットフォームからコメント受信時 | コメント取り込み通知 |
| `highlight.created` | 注目コメントをピックアップ時 | 注目コメントの記録 |
| `mod.action` | モデレーション操作実行時 | 操作内容の記録 |

すべてのイベントは **スキーマ検証**（event-envelope-0.1.schema.json）を通過してから発行する（Guardrail G-6）。

## HUD 字幕表示

- `tts.done` イベントを Consumer として受信する
- `tts.done.payload.text`（LLM 応答テキスト）を HUD に表示する
- 表示後に `hud.caption` を発行して C2 に保存（HUD リプレイ・監査用）

```json
{
  "type": "hud.caption",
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

## コメントモデレーション段階制御

V2 はコメントを取り込んだ後、以下の段階で制御する:

| アクション | 内容 |
|-----------|------|
| `hide_hud` | HUD 表示を抑制する（コメントは残す） |
| `queue` | 保留にして人間の確認を待つ |
| `auto_hide` | 自動で非表示にする |
| `delete` | 削除する |
| `block` | 投稿者をブロックする |

モデレーションは **ヒューマンインザループ前提**（誤爆より慎重さを優先）。
`approved_by` フィールドで `human` / `auto` を区別して C2 に記録する。

## コメントプライバシー

- `comment.ingested` の `author_id` は取り込み時に匿名化する
- 元の投稿者 ID は V2 内にのみ一時保持し、C2 には匿名化済み ID のみ送る

## 技術スタック

| 要素 | 技術 |
|------|------|
| 言語 | TypeScript / Node.js 20+ |
| パッケージ管理 | pnpm |
| スキーマ検証 | AJV v8 |
| Event Bus 購読 | Redis Streams（SSE 経由でブラウザにも配信） |

## 起動方法

```bash
cd aibyss-nautilus-v2
pnpm dev
```

ブラウザで `http://localhost:3200` を開くと HUD が表示される。

## 将来の拡張予定

- コメント潮流の可視化（サージ検出）
- 注目コメントの自動ハイライト（`highlight.created`）
- 配信反省会機能（C2 の `/timeline` を参照）
- VAD（音声区間検出）/ push-to-talk 対応
