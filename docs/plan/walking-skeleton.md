# Walking Skeleton 実装計画

> v0.6 (2026-03-08) — Step 6 確認手順整備完了。

> **当時の計画です。いまの手順は [README](../../README.md)** を見てください。

---

## 目的

A.I.byss Suite の全サービスを「まず薄く一気に通す」こと。  
本物の STT / LLM / TTS に先立ち、**開発用エミッタ＋ダミー実装**でイベントフロー全体を疎通させ、その後 1 コンポーネントずつ本物に差し替える。

> 最初の縦スライスで通すイベント: `utterance.final` → `llm.final` → `tts.done` → `hud.caption`

---

## Step 別進捗

| Step | 対象リポ | 内容 | 状態 |
|------|---------|------|------|
| **1** | aibyss-workspace | Redis Streams (Event Bus) を Docker Compose で起動 | ✅ 完了 |
| **2** | aibyss-coral-chronicle | DB + `append_event` + `POST /events` + `GET /timeline`（Bus なし単体） | ✅ 完了 |
| **3** | aibyss-coral-chronicle | Redis Streams Consumer 追加 | ✅ 完了 |
| **4** | aibyss-lab-lounge | 開発用テキストエミッタ → C2 + L2 の 2 サービス通し | ✅ 完了 |
| 5 | aibyss-nautilus-v2 | 最小 HUD → 全サービス通し＋`hud.caption` の C2 保存確認 | ✅ 完了 |
| **6** | 全リポ | 全体スモークテスト（受け入れ条件の全 A〜G を満たすことを確認） | ✅ 手順整備完了 |

---

## Step 1 詳細

### 目的

- Event Bus の実体（Redis Streams）を Docker Compose で一意に定義する
- 全開発者が同じ Redis バージョン・設定を使えるようにする
- 環境変数の命名を `.env.example` で確定し、後続 Step の実装に一貫した参照先を与える

### 決定事項

| 項目 | 決定内容 | 根拠 |
|------|---------|------|
| Event Bus 実装 | **Redis Streams** | Python / Node.js クライアントの成熟度。Consumer Group によるマルチサブスクライバーが標準機能。Docker Compose で容易に立ち上げ可能 |
| Redis バージョン | `redis:7-alpine` | 安定版かつ軽量 |
| 永続化方式 | AOF 有効 (`--appendonly yes`)、RDB 無効 (`--save ""`) | append-only の趣旨に合わせ、再起動後もメッセージが残ることを保証 |
| ストリームキー | `aibyss:events`（単一ストリーム） | v0.1 の全イベントを 1 ストリームに統一。スケール時に分割を検討 |
| Consumer Group 命名 | `cg-c2`（C2用）/ `cg-v2`（V2用） | プレフィックス `cg-` でグループと他キーを区別 |
| ポート | `6379:6379`（ホスト:コンテナ） | Redis 既定ポートをそのままホストに公開 |

### 追加・更新したファイル

| ファイル | 区分 | 内容 |
|---------|------|------|
| `docker-compose.yml` | **NEW** | Redis 7-alpine、AOF 永続化、`redis_data` 名前付き volume |
| `.env.example` | **NEW** | 全サービス共通の環境変数テンプレート |
| `.gitignore` | **UPDATE** | `docker-compose.override.yml` をコミット禁止に追加（`.env` は既存除外済み） |
| `README.md` | **UPDATE** | 起動ステップ・疎通確認コマンド・後続 Step 一覧を追記 |
| `docs/plan/walking-skeleton.md` | **NEW** | 本ファイル |

---

## 受け入れ条件（Walking Skeleton 全体）

以下をすべて満たしたとき、縦スライスが完成したとみなす。

| # | 確認内容 | 期待結果 |
|---|---------|---------|
| A | `GET /timeline?stream_id=<id>` | `utterance.final` / `llm.final` / `tts.done` / `hud.caption` の 4 件が `stream_idx` 昇順で返る |
| B | `stream_idx` の連番 | 4 件に `0, 1, 2, 3` が付与されている（欠番なし） |
| C | イベントの発行元 | `utterance.final` / `llm.final` / `tts.done` の `source = "lab-lounge"`、`hud.caption` の `source = "nautilus-v2"` |
| D | スキーマ準拠 | 全 4 件の `ver = "0.1"`、`event_id` が UUID 形式、全必須フィールドが存在する |
| E | V2 HUD 表示 | `http://localhost:3200` をブラウザで開いたとき、字幕エリアに LLM ダミー応答テキストが表示される |
| F | 重複排除 | `POST /events` に同一 `event_id` を 2 回送ると 1 回目 `201`、2 回目 `409`、DB には 1 件のみ保存 |
| G | 再起動耐性 | C2 を再起動後、`GET /timeline` でデータが保持されている |

---

## Guardrails — 後続 Step で必ず守ること

設計契約（`docs/design/system.md`）に対して壊しやすい箇所を列挙する。  
実装前に担当 Step の開発者が必ず確認すること。

### G-1: `stream_idx` は C2 の専権事項

L2 / V2 が publish する Event Envelope に `stream_idx` を含めてはならない。  
Event Envelope スキーマは `"additionalProperties": false` であるため、emitter が付与すると検証エラーになる。  
`stream_idx` は C2 が RAW に書き込む際に採番し（coral-chronicle.md §3.1）、ソートは常に `stream_idx` を使う。

### G-2: `POST /events` は L2/V2 の正規経路ではない

L2 / V2 のアプリコードに `POST /events` を呼ぶ HTTP ロジックを書いてはならない。  
正規の書き込み経路は常に Event Bus（Redis Streams `XADD`）のみ。  
`POST /events` はデバッグ・リプレイ用の補助入口（system.md §2.2）。

### G-3: `seq` を全体ソートキーに使わない

L2 と V2 は同一 `stream_id` に対して独立に `seq` を採番するため、`seq` だけでは全体の時系列を復元できない（system.md §5.4）。`GET /timeline` や監査の ORDER BY は必ず `stream_idx` を使う。

### G-4: Consumer Group 起動時の `BUSYGROUP` エラーを握り潰す

Redis に Consumer Group が既存の状態でサービスを再起動すると `BUSYGROUP Consumer Group name already exists` エラーが発生する。これは正常動作であり、C2・V2 の Consumer 初期化コードで必ず catch して無視する。

### G-5: Consumer は成功後に必ず XACK する

C2 / V2 の Consumer ループは `append_event()` または内部処理が成功した後にのみ `XACK` を呼ぶ。  
処理前や例外発生時に `XACK` すると、再起動後にメッセージが再配信されず永続化漏れが発生する。  
未 ACK メッセージは `XPENDING` で確認できる。

### G-6: V2 も `hud.caption` を publish する前にスキーマ検証を通す

L2 の `events.py` と同様に、V2 も `hud.caption` を組み立てた後、Event Bus に送る前に  
`event-envelope-0.1.schema.json` でのスキーマ検証を通すこと。  
スキーマ違反なイベントが Bus に流れると C2 側で静かに失敗しデバッグが困難になる。

### G-7: `trace_id` は将来 W3C Trace Context に揃える

v0.1 では UUIDv4 など任意文字列で仮実装してよいが、`trace_id` の形式は将来 W3C Trace Context  
（`traceparent` ヘッダー形式: `00-<traceId>-<parentId>-<flags>`）に揃える予定。  
実装時は TODO コメントを残し、フォーマットを固定しないこと（system.md §5.1）。

---

## Step 5 詳細

### 目的

- `tts.done` を Redis Streams から購読し `hud.caption` を生成・publish する
- SSE ベースのブラウザ HUD で字幕をリアルタイム表示する
- Walking Skeleton の全イベントフロー（`utterance.final` → `llm.final` → `tts.done` → `hud.caption`）を疎通させる

### 決定事項

| 項目 | 決定内容 | 根拠 |
|------|---------|------|
| ランタイム | Node.js 20+ / TypeScript / pnpm | V2 の設計方針 |
| HTTP サーバ | `node:http` 標準モジュール | 外部フレームワーク不要の最小実装 |
| スキーマ検証 | AJV v8 + ajv-formats | G-6 準拠。Python 側と同一 JSON Schema |
| Consumer Group ID | `$`（サーバ起動後の新着のみ） | HUD はリアルタイム字幕。古いメッセージ不要 |
| display_ms | `tts_done.payload.duration_ms ?? 4000` | 字幕表示時間を音声長に合わせる |
| 再発行ループ防止 | `event.type === "hud.caption"` で即 XACK & skip | 自分が publish した hud.caption を再処理しない |
| テスト | vitest + vi.mock（Redis・fs アクセスなし） | CI で Redis 不要 |

### 追加・更新したファイル

| ファイル | 区分 | 内容 |
|---------|------|------|
| `package.json` | **NEW** | pnpm プロジェクト定義、scripts: dev / typecheck / test |
| `tsconfig.json` | **NEW** | TypeScript 設定（ESNext / Bundler / noEmit） |
| `.env.example` | **NEW** | REDIS_URL / REDIS_STREAM_KEY / V2_HUD_PORT / AIBYSS_SCHEMA_PATH |
| `src/schema.ts` | **NEW** | AJV 検証ラッパー、スキーマ自動探索 |
| `src/events.ts` | **NEW** | `buildHudCaption()` — G-6 検証込み |
| `src/bus.ts` | **NEW** | `ensureConsumerGroup()` / `publishEvent()` |
| `src/server.ts` | **NEW** | HTTP サーバ（GET `/` / GET `/sse`）+ Consumer ループ |
| `public/index.html` | **NEW** | ブラウザ字幕 HUD（SSE クライアント、イベントログ） |
| `src/__tests__/events.test.ts` | **NEW** | buildHudCaption ユニットテスト 13 件 |
| `src/__tests__/bus.test.ts` | **NEW** | bus ユニットテスト 6 件（計 19/19 PASS） |
| `README.md` | **UPDATE** | セットアップ手順・アーキテクチャ図・Guardrails 表 |
| `.gitignore` | **UPDATE** | `node_modules/`, `dist/`, `.env` を追加 |

---

## Step 6 詳細

### 目的

- 受け入れ条件 A〜G をすべて手元で再現可能にする
- 4 イベントが通る・HUD が出る・C2 に残る・重複排除・再起動耐性を確認する

### 起動順序

```
1. Redis   (aibyss-workspace)       docker compose up -d
2. C2      (aibyss-coral-chronicle) uv run uvicorn coral_chronicle.main:app --host 127.0.0.1 --port 8100
3. V2      (aibyss-nautilus-v2)     pnpm dev
4. L2      (aibyss-lab-lounge)      uv run python -m lab_lounge.emitter "テキスト"
```

### 確認手順（PowerShell コピペ用）

```powershell
# ① L2 エミッタ実行 → stream_id をコピー
uv run python -m lab_lounge.emitter "今日の天気を教えて"

# ② stream_id をセット
$sid = "ここに stream_id"

# ③ A/B/C/D: タイムライン 4 件確認
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5

# ④ F: 重複排除テスト
$body = '{"ver":"0.1","event_id":"fffffff0-0000-4000-8000-000000000001","ts":"2026-01-01T00:00:00.000Z","stream_id":"dup-test","session_id":"s1","trace_id":"00000000000000000000000000000001","type":"utterance.final","source":"lab-lounge","payload":{"text":"dup"}}'
Invoke-RestMethod -Method Post -Uri "http://localhost:8100/events" -ContentType "application/json" -Body $body  # 201
Invoke-RestMethod -Method Post -Uri "http://localhost:8100/events" -ContentType "application/json" -Body $body  # 409

# ⑤ G: 再起動耐性（C2 を Ctrl+C → uv run uvicorn ... → 再確認）
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5
```

### 成功判定早見表

| # | 確認内容 | 期待値 | どこを見るか |
|---|---------|--------|-----------|
| A | タイムライン件数 | `total: 4` | `Invoke-RestMethod /timeline` |
| B | `stream_idx` 連番 | 0, 1, 2, 3 | 同上 |
| C | `source` | lab-lounge×3 / nautilus-v2×1 | 同上 |
| D | スキーマ準拠 | `ver:"0.1"` / UUID / 全必須フィールドあり | 同上 |
| E | HUD 字幕表示 | `http://localhost:3200` に字幕が表示される | ブラウザ |
| F | 重複排除 | 1回目 201 / 2回目 409 | Invoke-RestMethod の返値・例外 |
| G | 再起動耐性 | C2 再起動後も `total: 4` | `Invoke-RestMethod /timeline` |

### どのログを見れば成功か

| サービス | 成功ログ |
|---------|--------|
| C2 | `appended event_id=<uuid> stream_idx=<n>` が 4 行 |
| V2 | 起動時: `[v2] HUD サーバ起動:` / `[v2] Redis 接続完了:` が出ること |
| V2 | ブラウザ右上のイベントログ欄に `hud.caption` が 1 件追記されること |
| Redis | `XLEN aibyss:events` が 4 以上 |

### 追加・更新したファイル

| ファイル | 区分 | 内容 |
|---------|------|------|
| `aibyss-workspace/README.md` | **UPDATE** | Step 6 手順節（起動順序・確認コマンド・成功判定表） |
| `aibyss-coral-chronicle/README.md` | **UPDATE** | Step 6 スモークテスト確認コマンド節 |
| `aibyss-lab-lounge/README.md` | **UPDATE** | Step 6 L2 の役割節（stream_id コピー手順） |
| `aibyss-nautilus-v2/README.md` | **UPDATE** | G-3 追加・Step 6 V2 成功判定節 |
| `docs/plan/walking-skeleton.md` | **UPDATE** | テスト件数修正・Step 6 詳細節追加・v0.6 |

---

## 非スコープ（Walking Skeleton 全体）

- 本物のマイク入力・STT / LLM / TTS
- 本番コメント取得（YouTube / Twitch API）
- Embedding / VectorDB / RAG
- Deep Lane / Moderation の本実装
- 高度な HUD デザイン
- MinIO / Meilisearch / Qdrant（後続 Step で Docker Compose に追加予定）
