# Nautilus V2 設計

> v0.1 (2026-03-04) — 実装前の初版。

---

## 1. 責務の要約

**Nautilus V2 は「操船輪」**。配信中の潮流（コメントの波）を読み、配信者の認知負荷を下げる HUD を提供する。配信後は Coral Chronicle を参照して反省会・企画会議を加速する。

**やらないこと**: 一次情報（正史）の保持（→ Coral Chronicle）。リアルタイム会話処理（→ Lab Lounge）。

---

## 2. 全体構造

```
  外部プラットフォーム（YouTube / Twitch 等）
      │ コメントストリーム
      ▼
  ┌──────────────────────────────────────────────────────┐
  │  Nautilus V2                                         │
  │                                                      │
  │  ┌─────────────────┐     ┌──────────────────────┐   │
  │  │ Comment Ingester│────►│  Fast Lane           │   │
  │  │ （取り込み・     │     │  (数百ms〜数秒)      │   │
  │  │   文脈リンク付与）     │  流速/語バースト/偏り │   │
  │  └─────────────────┘     │  急なネガティブ増     │   │
  │          │               └──────────┬───────────┘   │
  │          │                          │               │
  │          │               ┌──────────▼───────────┐   │
  │          └──────────────►│  Deep Lane           │   │
  │                          │  (数十秒〜数分)      │   │
  │       Event Bus から      │  embedding clustering │   │
  │       utterance.final    │  重要コメント抽出     │   │
  │       llm.final 等を購読 │  後追い要約          │   │
  │                          └──────────┬───────────┘   │
  │                                     │               │
  │  ┌──────────────────────┐           │               │
  │  │  Moderation Engine   │◄──────────┘               │
  │  │  (4 段階制御)        │                           │
  │  └──────────────────────┘                           │
  │          │                                           │
  │          ▼                                           │
  │  ┌───────────────────┐    publish: hud.caption       │
  │  │  HUD / UI Layer   │──────────────────────────►   │
  │  │  Web アプリ       │    publish: highlight.created  │
  │  │  チャット UI      │    publish: mod.action        │
  │  └───────────────────┘    publish: comment.ingested  │
  │                                                      │
  └──────────────────────────────────────────────────────┘
          ▲               │
          │ query         │ write (notes / audit)
          ▼               ▼
         Coral Chronicle
```

---

## 3. コンポーネント詳細

### 3.1 Comment Ingester

外部プラットフォームからコメントを取り込み、文脈リンクを付与して Event Bus に発行する。

**処理フロー：**
```
1. プラットフォーム API / WebSocket からコメント受信
2. author_id を sha256 で匿名化（プラットフォーム別にソルト分離）
3. 文脈リンクの付与
   - 受信時刻 ±15 秒以内の utterance.final を Event Bus / local cache から検索
   - 見つかれば context_refs.utterance_id にセット
4. comment.ingested を Event Bus に発行
   → Coral Chronicle が自動で RAW に append
```

**取り込みモード：**
- ライブ中: WebSocket / SSE（低遅延）
- 配信後: REST API バッチ取得

### 3.2 Fast Lane（低遅延分析）

**目標レイテンシ**: 数百 ms〜数秒

| 分析項目 | 手法 | 出力先 |
|---------|------|--------|
| コメント流速 | 直近 N 秒のカウント | HUD ゲージ |
| 急増ワード検出 | スライディングウィンドウ TF 比較 | HUD 通知 |
| ネガティブ急増 | 感情スコア ルールベース | Moderation Engine |
| 注目コメント候補 | 質問検出・キーワードマッチ | HUD ピックアップ |

### 3.3 Deep Lane（深掘り分析）

**目標レイテンシ**: 数十秒〜数分

| 分析項目 | 手法 | 出力先 |
|---------|------|--------|
| 話題クラスタリング | テキスト Embedding + KMeans / HDBSCAN | NOTE (type: "topic") → Coral Chronicle |
| 重要コメント抽出 | スコアリング + LLM 要約 | highlight.created → Coral Chronicle |
| 後追い要約 | LLM | NOTE (type: "summary") → Coral Chronicle |

### 3.4 Moderation Engine（4 段階制御）

誤爆を最小化するため、段階を踏む。**最終削除はヒューマンインザループ前提**。

```
Stage 1: HUD 上で非表示（配信者の視野から除く、配信には影響なし）
           │ 確度低〜中：自動
           ▼
Stage 2: 保留キュー（承認待ち）
           │ 確度中：自動提案 → 配信者が承認
           ▼
Stage 3: 自動非表示 / タイムアウト（高確度スパム等）
           │ 確度高：自動実行
           ▼
Stage 4: 削除 / ブロック（最終手段）
           │ 常にヒューマンインザループ
           ▼
        mod.action イベントを発行 → Coral Chronicle に監査ログとして append
```

**mod.action 発行ルール：**
- `approved_by: "auto"` はステージ 3 以下のみ
- `approved_by: "human"` はステージ 2・4（配信者が UI 上で承認した場合）
- `evidence` フィールドに「なぜそう判断したか」を必ず記録

### 3.5 HUD（Web アプリ）

配信者が OBS のブラウザソースまたはサブモニターで閲覧するUI。

**表示要素：**
```
┌─────────────────────────────────────────────────┐
│  [流速ゲージ]  [話題クラスタ Top3]  [AI状態]    │
│                                                 │
│  ピックアップコメント                           │
│  ┌─────────────────────────────────────────┐   │
│  │ ★ 視聴者名: すごい！これがわからない    │   │
│  │   [理由: 質問] [承認] [スキップ]         │   │
│  └─────────────────────────────────────────┘   │
│                                                 │
│  [字幕エリア]                                   │
│  今日の東京は晴れです。                         │
└─────────────────────────────────────────────────┘
```

**字幕（hud.caption）の表示ロジック：**
- Event Bus の `tts.done` を購読し、`payload.text` を字幕に表示
- 表示継続は `tts.done.payload.duration_ms` に合わせてフェードアウト
- Nautilus V2 が `hud.caption` イベントを Event Bus に発行→ 自分の HUD に通知（ループバック形式）、かつ Coral Chronicle が購読・保存
- `hud.caption` は表示位置・スタイル・字幕表示時間の正確な記録を持つため、HUD リプレイは `tts.done` ではなく `hud.caption` を2優先する

---

## 4. 配信後機能

### 4.1 コメント回収

```
配信終了後 N 分に自動実行（TBD）:
1. プラットフォーム アーカイブ API からコメント一括取得
2. comment.ingested を一括発行 → Coral Chronicle に RAW append
3. 配信後用のシーン境界を Coral Chronicle timeline から推定（将来）
```

### 4.2 反省会サポート

Coral Chronicle の `GET /timeline` + `GET /retrieve` を組み合わせて根拠リンク付きで提示。

**反省会フロー：**
```
配信者: 「今日の盛り上がりポイントを見せて」
    │
    ▼
Nautilus V2 チャット UI
    │ Coral Chronicle timeline (stream_id, t0=start, t1=end)
    ├──► 時系列イベント取得
    │
    │ Deep Lane の NOTE (type: "highlight") を要約
    └──► 根拠コメント + 発話セグメントを紐付けて表示
```

### 4.3 企画サポート（将来）

Coral Chronicle の過去複数回の NOTE を横断検索し、成功パターン・失速パターンを抽出。

---

## 5. イベント発行まとめ

| イベント | タイミング | 主な購読先 |
|---------|----------|----------|
| `comment.ingested` | コメント取り込み時 | Coral Chronicle |
| `highlight.created` | Fast/Deep Lane が注目判定 | Coral Chronicle |
| `mod.action` | Moderation 操作実行時 | Coral Chronicle |
| `hud.caption` | AI 発話の字幕表示時 | Coral Chronicle（HUD リプレイ・監査用） |

---

## 6. Event Bus 購読まとめ

| 購読イベント | 目的 |
|------------|------|
| `utterance.final` | 文脈リンク更新・字幕表示 |
| `llm.final` | チャット表示更新 |
| `tts.done` | 字幕 (hud.caption) トリガー・AIステータス更新 |

---

## 7. 設定値・環境変数（案）

**非機密設定**（リポジトリへのコミット可）:

```
V2_PLATFORM=youtube                 # 接続プラットフォーム
V2_COMMENT_CONTEXT_WINDOW_MS=15000  # 文脈リンク ±ms
V2_FAST_LANE_WINDOW_S=10            # 流速計算ウィンドウ秒
V2_DEEP_LANE_INTERVAL_S=30          # Deep Lane 実行間隔
V2_MOD_AUTO_THRESHOLD=0.90          # 自動非表示の確度閾値
V2_EMBEDDING_MODEL=text-embedding-3-small  # v0.1: 外部 API 使用（将来ローカルモデルへ置換可能）
C2_API_URL=http://localhost:8100
V2_HUD_PORT=3200
```

**機密情報**（`.env` に記載・コミット禁止）:

```
V2_PLATFORM_API_KEY=...            # YouTube / Twitch API 認証キー
V2_PLATFORM_CLIENT_SECRET=...      # OAuth クライアントシークレット（OAuth 利用時）
OPENAI_API_KEY=sk-...              # Embedding API 認証（text-embedding-3-small 等）
C2_API_KEY=...                     # Coral Chronicle REST API 認証トークン（TBD）
```

> **実行環境**: HUD フロントエンド（Node.js 系）は `pnpm install` でプロジェクトローカルにパッケージ管理し、グローバルインストール禁止。Embedding は v0.1 では外部 API（`V2_EMBEDDING_MODEL` で指定）を利用するため `OPENAI_API_KEY` が必要。将来ローカルモデルへの置換を想定した設計とする（`system.md` § 1 原則 6）。Python 処理が発生する場合は `uv` + `.venv` で管理する。Event Bus や外部 DB は Docker Compose で起動する（`system.md` § 5.6）。機密情報は `.env` で管理し、`.env.example` に変数名のみを記載してリポジトリに含める（`system.md` § 5.7）。

---

## 8. 未決事項 (TBD)

- HUD フロントエンドの技術選定（OBS WebSocket / Electron / ブラウザ単体）― いずれも `pnpm` でローカル管理（`system.md` § 5.6）
- プラットフォーム API の対応範囲（YouTube のみか Twitch 等も）
- Fast Lane のネガティブ検出モデル（ルールベース vs 軽量 ML）
- Deep Lane のクラスタリングアルゴリズムの選定（KMeans / HDBSCAN）
- シーン境界の自動検出ロジック（話題変化の閾値）
- 配信後コメント回収のトリガータイミング
- `author_id` 匿名化のソルト管理（Nautilus V2 内に留める設計の詳細）
- チャット UI の対話エンジン（LLM 直呼び vs Lab Lounge 経由）
- Event Bus 接続先の確定― 最終選定後は Docker Compose で起動（`system.md` § 5.6）
