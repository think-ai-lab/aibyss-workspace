# Lab-Lounge（L2）— 会話ランタイム

## 役割・責務

AITuber との会話を **止めずに・速く・安定して** 成立させる会話実行基盤。

- **入力経路**: テキスト直接入力 / 音声ファイル（--audio-file） / マイクリアルタイム録音
- **出力**: Redis Streams に 3 イベント（utterance.final / llm.final / tts.done）を発行
- **原則**: フォールバック必須。LLM・TTS・RAG が失敗しても会話を止めない

## 会話パイプライン

### 基本フロー（RAG オフ）

```
STT（音声→テキスト）→ LLM（応答生成）→ TTS（テキスト→音声）
```

### 拡張フロー（RAG オン）

```
STT → Retrieve（知識ベース検索）→ LLM（知識を参照して応答生成）→ TTS
```

Retrieve ステップは `L2_ENABLE_RAG=true` のときのみ実行する。
失敗 / タイムアウト時は Retrieve をスキップして非 RAG で続行する（フォールバック）。

## イベント発行

1 回の会話で以下 3 イベントを順番に発行する:

| イベント | 内容 | links |
|---------|------|-------|
| `utterance.final` | STT テキスト確定 | なし |
| `llm.final` | LLM 応答確定 | utterance.final |
| `tts.done` | TTS 完了（音声ファイル URL） | llm.final |

## 主要コンポーネント

| ファイル | 役割 |
|---------|------|
| `pipeline.py` | 3 イベントを順番に組み立てて publish |
| `stt.py` | STT アダプタ（OpenAI Whisper API） |
| `llm.py` | LLM アダプタ（OpenAI） |
| `graph.py` | LangGraph 1-node グラフ（LLM 呼び出し） |
| `tts.py` | TTS アダプタ（VOICEVOX / edge-tts） |
| `retriever.py` | Retriever インターフェース（将来 C2 差し替え可能） |
| `kb_loader.py` | Markdown ドキュメント読み込み・チャンク化 |
| `audio_io.py` | マイク録音・スピーカー再生 |
| `run_once.py` | 1 往復会話 CLI |
| `bus.py` | Redis Streams publisher（XADD） |
| `observability.py` | LangSmith 観測ヘルパー |

## TTS プロバイダ

| プロバイダ | 出力形式 | 用途 |
|-----------|---------|------|
| `voicevox` | WAV | **標準（推奨）**。ローカル Docker で起動 |
| `edge_tts` | MP3 | 再生なし or WAV 変換ありの環境のみ |

VOICEVOX スピーカー ID 例: `89`（Voidoll / オクタメイドの声）

## 主要環境変数

| 変数 | デフォルト | 説明 |
|------|----------|------|
| `L2_USE_REAL_STT` | `false` | true: OpenAI Whisper API を使用 |
| `L2_USE_REAL_LLM` | `false` | true: real LLM を使用 |
| `L2_USE_REAL_TTS` | `false` | true: real TTS を使用 |
| `L2_TTS_PROVIDER` | `voicevox` | TTS プロバイダ |
| `L2_TTS_VOICE` | `89` | スピーカー ID（voicevox の場合） |
| `L2_ENABLE_RAG` | `false` | true: 知識ベース検索を有効化 |
| `L2_RAG_TOP_K` | `3` | 取得する文書数 |
| `L2_KB_PATH` | `./data/index` | index の配置パス |
| `L2_SILENCE_THRESHOLD` | `0.005` | 無音判定しきい値（float32 RMS） |

## RAG 設計方針（Grounded E2E v1）

- **L2 ローカル実装**: C2 に依存せず、ローカルの index ファイルで RAG を動作させる
- **Retriever 抽象化**: 将来 C2 API に差し替え可能な設計
- **フォールバック必須**: RAG 失敗時は非 RAG で会話を継続
- **answer_mode**: `grounded`（RAG あり）/ `fallback`（RAG 失敗時）を LangSmith メタデータで記録
- **query rewrite なし**: STT テキストをそのままクエリとして使用（top-k 固定）

## フォールバック設計

| 障害 | 動作 |
|------|------|
| STT 失敗 | 処理を中断（LLM/TTS には進まない） |
| RAG タイムアウト / 失敗 | RAG スキップして非 RAG で LLM 呼び出し |
| LLM エラー | 定型フォールバック応答を返す |
| TTS 失敗 | テキストのみ保存、音声なしで tts.done を発行 |
| 再生失敗（MP3 等） | 警告ログのみ。PipelineResult は返す |

## 知識ベース管理

```
aibyss-workspace/docs/kb/   ← 真実源（正本。git 管理）
aibyss-lab-lounge/data/index/ ← ビルド生成物（.gitignore 対象）
```

index は `scripts/build_index.py` で生成する。seed corpus を更新した場合は再実行が必要。
