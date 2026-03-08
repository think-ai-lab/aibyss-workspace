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
| **C2** | [aibyss-coral-chronicle](../aibyss-coral-chronicle) | 歴史書 | Event ingest・append-only RAW 永続化（正史）・索引/検索/リプレイ。将来: Derivers（NOTE/Embedding/集計） |
| **V2** | [aibyss-nautilus-v2](../aibyss-nautilus-v2) | 操舵輪 | コメント潮流可視化 HUD・モデレーション・事後分析・反省会/企画サポート |
| **WS** | aibyss-workspace *(ここ)* | 港 | 共通ドキュメント・スキーマ・テンプレート |

### データの流れ

```
Lab Lounge ──(emit_event)───────────────────► Coral Chronicle  RAW store（append-only / 正史）
                                                   │
Lab Lounge ──(retrieve: 必要時のみ RAG)◄──────────┤  NOTE / Index（再生成可能な派生）
                                                   │         ▲
Nautilus V2 ──(分析結果 NOTE / モデ操作)───────────┘─────────┘
Nautilus V2 ──(query_timeline: 反省会/企画)◄─── Coral Chronicle
```

---

## このリポの格納物

| パス | 内容 |
|------|------|
| [`docs/architecture.md`](docs/architecture.md) | サービス全体像・イベントフロー・通信方針 |
| [`docs/design/`](docs/design/) | **詳細設計ドキュメント**（system / lab-lounge / coral-chronicle / nautilus-v2） |
| [`specs/event-envelope-0.1.schema.json`](specs/event-envelope-0.1.schema.json) | 全サービス共通の Event Envelope スキーマ |
| [`specs/examples/`](specs/examples/) | イベント type ごとの JSON サンプル |

---

## ローカル実行の流れ

Walking Skeleton の実装状況に合わせて段階的に整備しています。  
各 Step の詳細と決定事項は [`docs/plan/walking-skeleton.md`](docs/plan/walking-skeleton.md) を参照してください。

### Step 1 — インフラ起動（Redis Streams のみ）

> **現在の状態**: Step 1 実装済み。Redis (Event Bus) のみ起動できます。  
> C2 / L2 / V2 の実装は後続 Step で追加予定です。

#### 前提

- [Docker Desktop](https://www.docker.com/products/docker-desktop/) がインストール済みであること
- 全リポジトリを同じ親ディレクトリに clone 済みであること

```bash
git clone https://github.com/aibyss/aibyss-lab-lounge
git clone https://github.com/aibyss/aibyss-coral-chronicle
git clone https://github.com/aibyss/aibyss-nautilus-v2
git clone https://github.com/aibyss/aibyss-workspace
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

### 後続 Step（実装予定）

| Step | 内容 |
|------|------|
| Step 2 | C2: DB + `append_event` + `POST /events` + `GET /timeline`（Bus なし単体） |
| Step 3 | C2: Redis Streams Consumer 追加 |
| Step 4 | L2: 開発用テキストエミッタ → C2 + L2 通し |
| Step 5 | V2: 最小 HUD → 全サービス通し + `hud.caption` の C2 保存確認 |
| Step 6 | 全体スモークテスト |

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
  "seq": 1,                          // 推奨: stream 内順序番号
  "links": ["<event_id>"]            // 推奨: 因果リンク（UUID または ULID）
}
```

- スキーマ: [`specs/event-envelope-0.1.schema.json`](specs/event-envelope-0.1.schema.json)
- サンプル: [`specs/examples/`](specs/examples/)
- 設計背景: [`docs/architecture.md`](docs/architecture.md)