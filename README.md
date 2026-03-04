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

## ローカル実行の流れ（暫定）

> 各サービスの実装が固まり次第、このセクションを更新します。

```bash
# 1. 全リポを同じ親ディレクトリに clone
git clone https://github.com/aibyss/aibyss-lab-lounge
git clone https://github.com/aibyss/aibyss-coral-chronicle
git clone https://github.com/aibyss/aibyss-nautilus-v2
git clone https://github.com/aibyss/aibyss-workspace

# 2. 各リポで環境変数ファイルをコピー
cp .env.example .env   # 各サービスのリポ内で実行

# 3. インフラを起動（Event Bus / DB — 実装時に docker-compose.yml を整備予定）
docker compose up -d

# 4. 各サービスを起動（Node.js 系）
pnpm install && pnpm dev

# 5. 各サービスを起動（Python 系）
uv sync && uv run uvicorn app.main:app --reload
```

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