# aibyss-workspace

Think-AI Lab. のコアツール群 **Lab Lounge / Coral Chronicle / Nautilus V2** の開発を横断的に支える **「港」リポジトリ**。  
実装コードは持たず、共通ドキュメント・スキーマ・テンプレートのみを集約します。

---

## 3 ツールの役割

> **Lab Lounge が現場を回し、Coral Chronicle が正史を残し、Nautilus V2 が潮流を読む。**  
> 3 つが揃って「崩れない配信体験 × 改善が回る運用」が成立します。

| 識別子 | リポジトリ | 一言 | 主な責務 |
|--------|-----------|------|---------|
| **L2** | [aibyss-lab-lounge](../aibyss-lab-lounge) | 会話ランタイム | STT / LLM / TTS・ツール呼び出し・会話ターン管理・イベント発行。低レイテンシ＆フォールバック重視 |
| **C2** | [aibyss-coral-chronicle](../aibyss-coral-chronicle) | 歴史書 | Event ingest・append-only RAW 永続化（正史）・意味検索 (sqlite-vec + voyage-4-large)・会話メモリ RAG・Embedding Deriver |
| **V2** | [aibyss-nautilus-v2](../aibyss-nautilus-v2) | 操舵輪 | 字幕・吹き出し・キャラ状態の HUD overlay（OBS / WebSocket）【実装済】／コメント潮流分析・モデレーション・反省会/企画サポート【将来構想】 |
| **WS** | aibyss-workspace *(ここ)* | 港 | 共通ドキュメント・スキーマ・テンプレート |

### データの流れ

```mermaid
flowchart LR
    L2["Lab Lounge<br/>（会話ランタイム）"]
    BUS["Redis Streams<br/>aibyss:events（Event Bus）"]
    C2["Coral Chronicle<br/>RAW 永続化（正史）+ 意味検索"]
    V2["Nautilus V2<br/>HUD 生成"]
    BR["Browser / OBS overlay"]
    OBS["OBS Studio<br/>（立ち絵 pose/emotion）"]
    L2 -->|XADD イベント| BUS
    BUS -->|XREADGROUP cg-c2| C2
    BUS -->|XREADGROUP cg-v2| V2
    V2 -->|XADD hud.caption| BUS
    L2 -.->|HTTP GET /retrieve（RAG 参照）| C2
    V2 -->|WebSocket /ws| BR
    L2 -->|OBS WebSocket| OBS
```

- **サービス間イベント**: Redis Streams（`aibyss:events`）。L2 が発行、C2（`cg-c2`）と V2（`cg-v2`）が購読。V2 は `hud.caption` を発行し直し、それも C2 に残る。
- **RAG 参照**: L2 → C2 を HTTP（`GET /retrieve`・`/retrieve/recent`）で同期参照。
- **HUD 配信**: V2 → ブラウザ overlay を WebSocket（`/ws`）で broadcast。
- **立ち絵**: L2 → OBS を OBS WebSocket で制御（音声と同様に out-of-band）。

> 全体像と一発話のイベントライフサイクルは編集可能な draw.io 図を参照（diagrams.net / VS Code draw.io 拡張で開ける）:
> [`docs/diagrams/aibyss-suite-integration.drawio`](docs/diagrams/aibyss-suite-integration.drawio) ・ [`docs/diagrams/event-lifecycle.drawio`](docs/diagrams/event-lifecycle.drawio)

### イベント taxonomy

| type | source | 主な consumer | 用途 |
|------|--------|--------------|------|
| `utterance.final` | lab-lounge | C2 | STT 確定テキスト |
| `llm.final` | lab-lounge | C2 | LLM 応答（RAG メタ付き） |
| `tts.done` | lab-lounge | C2 / V2 | 音声合成完了 → V2 が hud.caption 化 |
| `bubble.update` | lab-lounge | V2 | OBS 吹き出し（speech_status / speech_content / raisehand） |
| `character.status.update` | lab-lounge | V2 | キャラ内部状態（7 状態）→ `/status` dashboard |
| `dispatcher.queue.update` / `dispatcher.handraise.update` | lab-lounge | V2 | 挙手・キュー状態（運用デバッグ HUD） |
| `hud.caption` | nautilus-v2 | C2 | 字幕表示用（tts.done / bubble.update から生成） |

> `stream_idx` は C2 が採番する専権フィールドで、Envelope には含めない（G-1）。

---

## このリポの格納物

| パス | 内容 |
|------|------|
| [`docs/architecture.md`](docs/architecture.md) | サービス全体像・イベントフロー・通信方針 |
| [`docs/diagrams/`](docs/diagrams/) | **draw.io 図**（統合全体図 / イベントライフサイクル / L2・C2・V2 内部構造 の 5 枚） |
| [`docs/design/`](docs/design/) | **詳細設計ドキュメント**（system / lab-lounge / coral-chronicle / nautilus-v2） |
| [`docs/plan/`](docs/plan/) | **スプリント計画**（walking-skeleton / real-e2e / grounded-e2e） |
| [`docs/kb/`](docs/kb/) | **seed corpus**（RAG 用 Markdown 文書の真実源 / 6 文書） |
| [`docs/handoff/`](docs/handoff/) | **引き継ぎメモ**（スプリント間の設計判断・背景情報） |
| [`specs/event-envelope-0.1.schema.json`](specs/event-envelope-0.1.schema.json) | 全サービス共通の Event Envelope スキーマ |
| [`specs/examples/`](specs/examples/) | イベント type ごとの JSON サンプル |

---

## ローカル実行の流れ

Walking Skeleton の実装状況に合わせて段階的に整備しています。  
各 Step の詳細と決定事項は [`docs/plan/walking-skeleton.md`](docs/plan/walking-skeleton.md) を参照してください。

### Step 1 — インフラ起動（Redis Streams のみ）

> **現在の状態** (2026-05-25):
> Walking Skeleton (Step 1-6) + Real E2E (Phase 1-5) + Grounded E2E v1 (RAG) + **Axis A〜D** (マルチキャラクター / 配信演出 / 意味検索・会話メモリ / Agent 自律化) + **Phase 0.5 系列** (挙手制自発介入・CharacterStatusManager・bubble 3 系統分離・SSE→WebSocket 移行・実走品質改善) まで実装済み。
> Redis / C2 / L2 / V2 すべてローカルで起動でき、L2 が C2 の意味検索 (sqlite-vec + Voyage AI) を使った RAG 応答を返し、V2 が OBS overlay に字幕・吹き出し・キャラ状態を WebSocket で配信する。
> テスト: L2 **1082 passed** / C2 **121 passed** / V2 **101 passed**。

#### 前提

- [Docker Desktop](https://www.docker.com/products/docker-desktop/) がインストール済みであること
- 全リポジトリを同じ親ディレクトリに clone 済みであること

```bash
git clone https://github.com/think-ai-lab/aibyss-lab-lounge
git clone https://github.com/think-ai-lab/aibyss-coral-chronicle
git clone https://github.com/think-ai-lab/aibyss-nautilus-v2
git clone https://github.com/think-ai-lab/aibyss-workspace
```

#### 1. 環境変数ファイルを用意する

```bash
# aibyss-workspace リポジトリのルートで実行
cp .env.example .env
# 必要に応じて .env の値を編集する（Step 1 は既定値のまま動作します）
```

#### 2. Redis を起動する

```bash
# aibyss-workspace リポジトリのルートで実行
docker compose up -d
```

#### 3. Redis の疎通を確認する

```bash
# PONG が返れば成功
docker compose exec redis redis-cli ping

# ストリームに手動でテストメッセージを送る（任意）
docker compose exec redis redis-cli XADD aibyss:events '*' test ping
# 読み取り確認
docker compose exec redis redis-cli XRANGE aibyss:events - +
```

#### 4. 停止・データ削除

```bash
# コンテナ停止（データは redis_data volume に保持される）
docker compose down

# データごと削除する場合（開発データが消える点に注意）
docker compose down -v
```

### 実装済み Step

| Step | 内容 |
|------|------|
| Step 2 | C2: DB + `append_event` + `POST /events` + `GET /timeline` |
| Step 3 | C2: Redis Streams Consumer 追加 |
| Step 4 | L2: 開発用テキストエミッタ → C2 + L2 通し |
| Step 5 | V2: 最小 HUD → 全サービス通し + `hud.caption` の C2 保存確認 |

---

### Step 6 — 全体スモークテスト

受け入れ条件 A〜G をすべて手元で通す手順。

> **前提**: 各リポジトリでそれぞれ `.env.example` を `.env` にコピー済みであること。  
> 既定値のままで動作するため、Redis をローカル既定ポートで使う場合は編集不要。

#### 起動順序（必ず順番通りに）

```
1. Redis   ← aibyss-workspace
2. C2      ← aibyss-coral-chronicle
3. V2      ← aibyss-nautilus-v2
4. L2      ← aibyss-lab-lounge（エミッタで 1 パス流す）
```

#### 1. Redis を起動する

```powershell
cd aibyss-workspace
docker compose up -d
docker compose exec redis redis-cli ping   # -> PONG
```

#### 2. C2 を起動する（別ターミナル）

```powershell
cd aibyss-coral-chronicle
uv run uvicorn coral_chronicle.main:app --host 0.0.0.0 --port 8100
```

成功ログ: `Consumer Group 'cg-c2' を確認/作成しました`

#### 3. V2 を起動する（別ターミナル）

```powershell
cd aibyss-nautilus-v2
pnpm dev
```

成功ログ: `[v2] HUD サーバ起動: http://localhost:3200`  
成功ログ: `[v2] Redis 接続完了: redis://localhost:6379`

ブラウザで `http://localhost:3200` を開いておく（字幕エリアが白枠で表示されれば待機中）。

#### 4. L2 エミッタを実行する（別ターミナル）

```powershell
cd aibyss-lab-lounge
uv run python -m lab_lounge.emitter "今日の天気を教えて"
```

出力の `stream_id` をコピーしておく（次の確認で使用）。

#### 5. 受け入れ条件を確認する

```powershell
# stream_id を変数に代入（エミッタ出力からコピー）
$sid = "ここに stream_id を貼り付け"

# A/B/C/D: タイムライン 4 件確認
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5

# E: V2 HUD 字幕表示 → ブラウザで確認済みであればOK

# F: 重複排除（期待: 1回目 201、2回目 409）
$body = '{"ver":"0.1","event_id":"fffffff0-0000-4000-8000-000000000001","ts":"2026-01-01T00:00:00.000Z","stream_id":"dup-test","session_id":"s1","trace_id":"00000000000000000000000000000001","type":"utterance.final","source":"lab-lounge","payload":{"text":"dup"}}'
Invoke-RestMethod -Method Post -Uri "http://localhost:8100/events" -ContentType "application/json" -Body $body
# -> inserted: True  (201)
Invoke-RestMethod -Method Post -Uri "http://localhost:8100/events" -ContentType "application/json" -Body $body
# -> 409 エラーが出れば OK

# G: 再起動耐性（C2 を Ctrl+C → 再起動後に timeline が残ることを確認）
# C2 再起動後に再度:
Invoke-RestMethod "http://localhost:8100/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5
```

#### 成功判定

| # | コマンド | 期待される結果 |
|---|---------|-------------|
| A | `GET /timeline?stream_id=$sid` | `total: 4`、type: utterance.final / llm.final / tts.done / hud.caption |
| B | 同上 | `stream_idx`: 0, 1, 2, 3（欠番なし） |
| C | 同上 | source: lab-lounge × 3、nautilus-v2 × 1（hud.caption） |
| D | 同上 | `ver: "0.1"`、`event_id` が UUID 形式、全必須フィールドあり |
| E | ブラウザ `http://localhost:3200` | 字幕エリアに LLM ダミー応答テキストが表示される |
| F | 同一 `event_id` を 2 回 POST | 1 回目 `201`、2 回目 `409` |
| G | C2 再起動後に `GET /timeline` | データが保持されている |

#### どのログを見れば成功か

| サービス | 成功ログ |
|---------|---------|
| C2 | `appended event_id=<uuid> stream_idx=<n>` が 4 行出る |
| V2 | `[v2]` ログが tts.done を受信し hud.caption を publish したことを示す |
| V2 | ブラウザのイベントログ欄に `hud.caption` が 1 件追記される |
| Redis | `docker compose exec redis redis-cli XLEN aibyss:events` が `4` 以上 |

### テスト方針（暫定）

| フェーズ | 内容 | コマンド例 |
|----------|------|-----------|
| ユニット | 関数・クラス単体 | `pnpm test` / `uv run pytest` |
| 統合 | サービス内 DB / キャッシュ結合 | `pnpm test:integration` |
| E2E | サービス間イベントフロー全通し | `pnpm test:e2e`（CI 環境のみ予定） |
| スキーマ検証 | Event Envelope の JSON 検証 | `ajv validate -s specs/event-envelope-0.1.schema.json -d specs/examples/*.json` |

CI は **GitHub Actions** で構成予定（各リポに `.github/workflows/` を追加）。

---

## Event Envelope

Lab Lounge・Coral Chronicle・Nautilus V2 間の非同期イベントはすべて共通フォーマットで流します。

```jsonc
{
  "ver": "0.1",
  "event_id": "01hw3z...",          // 一意な文字列: ULID / UUIDv7 / UUIDv4 等
  "ts": "2026-03-04T10:00:00.000Z", // ISO 8601 / UTC
  "stream_id": "<配信/音声ストリーム識別子>",
  "session_id": "<ユーザーセッション識別子>",
  "trace_id": "<W3C Trace Context 推奨>",
  "type": "<domain>.<action>",      // 例: utterance.final / llm.final / tts.done
  "source": "<送信元サービス識別子>", // 例: lab-lounge
  "payload": { /* type ごとに異なる */ },
  "seq": 1,                          // 推奨: publisher-local な補助番号（全体順序には使わない）
  "links": ["<event_id>"]            // 推奨: 因果リンク（UUID または ULID）
}
```

- スキーマ: [`specs/event-envelope-0.1.schema.json`](specs/event-envelope-0.1.schema.json)
- サンプル: [`specs/examples/`](specs/examples/)
- 設計背景: [`docs/architecture.md`](docs/architecture.md)

---

## 真実源（Source of Truth）

| 関心領域 | 真実源 |
|---------|--------|
| 実装進捗 / 受け入れ条件 / Guardrails | [`docs/plan/walking-skeleton.md`](docs/plan/walking-skeleton.md) |
| real E2E 実行手順（Phase 1〜5 通し）| [`docs/plan/real-e2e.md`](docs/plan/real-e2e.md) |
| Grounded E2E スプリント計画（RAG 統合）| [`docs/plan/grounded-e2e.md`](docs/plan/grounded-e2e.md) |
| **Sprint 進捗 (Axis A〜C)** | **Notion: A.I.byss Suite ページ** |
| C2 意味検索設計 (v0.2) | [`docs/design/coral-chronicle.md`](docs/design/coral-chronicle.md) §4.3 / §9.4 |
| L2 retriever 設計 (RRF) | [`docs/design/lab-lounge-retriever.md`](docs/design/lab-lounge-retriever.md) |
| スプリント設計判断の背景・引き継ぎ情報 | [`docs/handoff/sprint-context.md`](docs/handoff/sprint-context.md) |
| RAG 用 seed corpus（真実源）| [`docs/kb/`](docs/kb/) |
| サービス設計契約（通信方針・責務境界） | [`docs/design/system.md`](docs/design/system.md) および各サービス設計（`docs/design/`） |
| Event Envelope フォーマット | [`specs/event-envelope-0.1.schema.json`](specs/event-envelope-0.1.schema.json) |
| 各サービスの操作手順 | 各リポジトリの `README.md` |

> 矛盾が生じた場合は上記の優先順で真実源を参照し、README 側を修正する。