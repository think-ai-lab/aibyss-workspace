# Lab Lounge 設計

> v0.1 (2026-03-04) — 実装前の初版。

---

## 1. 責務の要約

**Lab Lounge は「会話ランタイム」**。AITuber との会話を低レイテンシ・フォールバック重視で成立させる。LLM は外部 API を使い、それ以外（VAD/STT/TTS）はできるかぎりローカルで実行する。

**やらないこと**: 長期記憶の整理・統計・レポート生成。これらは Coral Chronicle / Nautilus V2 が担う。

---

## 2. パイプライン全体構造

```
  [マイク]
      │
      ▼
  ┌──────────────────────────────────────────────────┐
  │  Lab Lounge Pipeline                             │
  │                                                  │
  │  ┌─────────┐                                     │
  │  │   VAD   │  発話区間の検出（ローカル）           │
  │  └────┬────┘                                     │
  │       │ audio segment                            │
  │       ▼                                          │
  │  ┌─────────┐                                     │
  │  │   STT   │  音声→テキスト（ローカル優先）       │
  │  └────┬────┘                                     │
  │       │ utterance.final (emit)                   │
  │       ▼                                          │
  │  ┌──────────────┐     ┌──────────────────┐       │
  │  │   Router     │────►│  RAG（任意実行）  │       │
  │  │  担当AI決定  │     │  Coral Chronicle  │       │
  │  └──────┬───────┘     │  Web search      │       │
  │         │             └────────┬─────────┘       │
  │         │  担当 + コンテキスト │                  │
  │         ▼                      ▼                  │
  │  ┌──────────────────────────────────────┐         │
  │  │   LLM Caller（外部 API）              │         │
  │  │   通常: 1 AI が返答                   │         │
  │  │   素材収集: 複数 AI → 最終整形 1 回  │         │
  │  └──────────────┬───────────────────────┘         │
  │                 │ llm.final (emit)                 │
  │                 ▼                                  │
  │  ┌──────────────────┐                             │
  │  │   TTS（ローカル）│                             │
  │  └──────────────────┘                             │
  │                 │ tts.done (emit)                  │
  │                 ▼                                  │
  │           [スピーカー]                             │
  └──────────────────────────────────────────────────┘
```

---

## 3. コンポーネント詳細

### 3.1 VAD（Voice Activity Detection）

| 項目 | 内容 |
|------|------|
| 実行場所 | ローカル |
| 役割 | 発話区間を検出し、STT に渡す audio segment を切り出す |
| 実装候補 | Silero VAD / WebRTC VAD |
| 設定パラメータ | 無音閾値・発話終了ウェイト時間（**TBD**） |

### 3.2 STT（Speech-to-Text）

| 項目 | 内容 |
|------|------|
| 実行場所 | ローカル優先（fallback: クラウド API） |
| 実装候補 | Whisper.cpp / faster-whisper |
| 出力 | テキスト・信頼度・単語タイムスタンプ |
| 発行イベント | `utterance.final` |
| フォールバック | 失敗時はターン継続（空の utterance としてスキップ） |
| 実行環境 | マイク依存のためローカル実行を許容（例外―`system.md` § 5.6）。Python パッケージは `.venv` 内に閉じる |

### 3.3 ルーター（AITuber 担当決定）

3 人の AITuber から応答担当を決定するコンポーネント。

**判定ロジック（優先順）：**
1. ユーザーが名前指定 → 指定された AITuber
2. 話題ドメインマッチ → キャラクター設定と一致する AI
3. 直前の発話者を避けるローテーション → デフォルト

**素材収集モード：**
- 特定トリガー（議論系・情報収集系の発話）で複数 AI が情報を出し合う
- 最終整形は 1 回（余分な LLM 呼び出し削減）
- **TBD**: トリガー条件の具体的な定義

### 3.4 RAG（Retrieval-Augmented Generation）

**実行条件：**
- Router が「RAG 有効」と判定した場合のみ実行（コスト・速度節約）
- トリガー例: 過去の会話を参照する質問 / 固有名詞が含まれる質問

**RAG フロー：**
```
1. utterance テキストをそのまま q パラメータとして
   Coral Chronicle GET /retrieve?q=<text>&budget_ms=600 に問い合わせ
   （embedding 化は C2 側で行い、Index 構築と同一モデルで整合を取る）
   └─ タイムアウト（600 ms）→ RAG スキップ、LLM をそのまま呼び出し
2. 上位 K 件のコンテキストを LLM プロンプトに注入
```

> **TBD（v0.2）**: embedding をクライアント（L2）側で計算して渡す形式への拡張も検討候補。

**Web 検索：**
- さらに「時事情報が必要」「Coral Chronicle にない情報」と判定した場合のみ
- タイムアウト: **TBD**（Coral Chronicle より短め想定）

### 3.5 LLM Caller

| 項目 | 内容 |
|------|------|
| 実行場所 | 外部 API（OpenAI / Anthropic 等） |
| フレームワーク | LangGraph（state machine で会話ターンを管理） |
| 発行イベント | `llm.final` |
| フォールバック | API エラー → 定型フォールバック応答を返す |

**LangGraph state に含める情報：**
```
- messages: 直近 N ターン（N = TBD、デフォルト 10）
- current_speaker: 担当 AITuber
- rag_context: 直前の検索結果
- last_tool_result: 最後のツール呼び出し結果
- session_id / stream_id: イベント紐付け用
```

### 3.6 TTS（Text-to-Speech）

| 項目 | 内容 |
|------|------|
| 実行場所 | ローカル優先 |
| 実装候補 | Style-Bert-VITS2 / VOICEVOX |
| 出力 | opus 音声ファイル → オブジェクトストレージ保存 → URL |
| 発行イベント | `tts.done` |
| フォールバック | TTS 失敗 → `tts.done` に `audio_url: null` で発行、テキストのみ Coral Chronicle 保存 |
| 実行環境 | スピーカー依存のためローカル実行を許容（例外―`system.md` § 5.6）。Python パッケージは `.venv` 内に閉じる |

---

## 4. フォールバック設計

**原則：どこかが失敗しても会話は止めない。**

```
┌─────────────────────────────────────────────────────────────┐
│ フォールバック ツリー                                         │
│                                                             │
│ VAD 失敗       → 一定時間後に再試行                          │
│ STT 失敗       → ターンをスキップし「もう一度話してください」 │
│ RAG タイムアウト → RAG なしで LLM 呼び出し                   │
│ Web 検索失敗   → Coral Chronicle 結果のみで LLM 呼び出し                  │
│ LLM 失敗(1回) → 別モデルにフォールバック（TBD）              │
│ LLM 失敗(全滅) → 「少し待ってください」定型応答              │
│ TTS 失敗       → テキスト結果は Coral Chronicle に保存、音声は省略        │
└─────────────────────────────────────────────────────────────┘
```

全フォールバック発動は `metric.latency` に `ok: false` で記録する。

---

## 5. 短期記憶（LangGraph State）

```
セッション単位で管理。セッション終了時は破棄。
長期記憶への昇格は Coral Chronicle の役割（Lab Lounge は関知しない）。

State:
  session_id         : string
  stream_id          : string
  messages           : Message[]     # 直近 N ターン
  current_speaker    : AITuber       # "reimu" | "marisa" | "alice"（TBD）
  rag_context        : string | null # 直前の検索結果
  last_tool_result   : any   | null
  pipeline_start_ts  : timestamp     # レイテンシ計測用
  fallback_count     : int           # フォールバック発動回数
```

---

## 6. イベント発行まとめ

| タイミング | イベント | 必須 links |
|----------|---------|-----------|
| STT 完了 | `utterance.final` | — |
| LLM 完了 | `llm.final` | `utterance.final` の event_id |
| TTS 完了 | `tts.done` | `llm.final` の event_id |
| 各ステージ完了 | `metric.latency` | 対象ステージの event_id |

---

## 7. 設定値・環境変数（案）

**非機密設定**（リポジトリへのコミット可）:

```
L2_STT_ENGINE=faster-whisper         # STT エンジン
L2_STT_MODEL=large-v3                # モデルサイズ
L2_LLM_MODEL=gpt-4o-mini             # デフォルト LLM
L2_LLM_FALLBACK_MODEL=gpt-3.5-turbo  # フォールバック LLM
L2_CONTEXT_TURNS=10                  # 短期記憶ターン数
L2_RAG_TIMEOUT_MS=600                # RAG タイムアウト
L2_LLM_TIMEOUT_MS=2000               # LLM タイムアウト
L2_TTS_ENGINE=style-bert-vits2       # TTS エンジン
L2_AUDIO_BUCKET=aibyss-raw           # 音声保存バケット
C2_API_URL=http://localhost:8100      # Coral Chronicle REST API
```

**機密情報**（`.env` に記載・コミット禁止）:

```
OPENAI_API_KEY=sk-...              # LLM API 認証（OpenAI）
ANTHROPIC_API_KEY=sk-ant-...       # LLM API 認証（Anthropic・フォールバック用）
C2_API_KEY=...                     # Coral Chronicle REST API 認証トークン（TBD）
L2_STT_CLOUD_API_KEY=...           # クラウド STT フォールバック用 API キー（TBD）
```

> **実行環境**: Python サービス全体は `uv sync` + `.venv` で管理する。Event Bus などの外部インフラは Docker Compose で起動する（`system.md` § 5.6）。VAD / STT / TTS はハードウェア依存のため例外としローカル実行とするが、Python パッケージ管理は `.venv` 内に限定する。機密情報は `.env` で管理し、`.env.example` に変数名のみを記載してリポジトリに含める（`system.md` § 5.7）。

---

## 8. 未決事項 (TBD)

- AITuber の識別子仕様（名前・キャラクター設定）
- ルーターの具体的なロジック（ルールベース vs LLM 分類）
- 素材収集モードのトリガー条件
- LLM フォールバックモデルの選定
- TTS エンジンの最終選定とキャラクターボイス設定
- VAD パラメータの調整値
- セッションの開始・終了条件（配信開始/終了に連動するか）
- Web 検索ツールの選定（SerpAPI / Brave Search 等）
- Event Bus 接続先の確定― 最終選定後は Docker Compose で起動（`system.md` § 5.6）
