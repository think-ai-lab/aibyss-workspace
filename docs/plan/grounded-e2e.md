# Grounded E2E v1 — スプリント計画

> v0.1 (2026-03-22) — Minimal RAG Integration + Baseline Hardening

> **当時の計画です。いまの手順は [README](../../README.md)** を見てください。

---

## 目的

Real E2E v1 の 3 経路 / 4 イベント / 観測可能性を守りつつ、
L2 が **最小知識ベースを参照して答える**状態を実現する。

- **公開イベント契約は増やさない**（4 イベントのまま）
- **RAG が失敗しても非 RAG で会話は成立する**
- retrieval の観測は `llm.final` メタデータ + LangSmith + ローカルログで行う

---

## 完了条件

| # | 条件 | 確認方法 |
|---|------|----------|
| G-E2E-1 | 既存 Real E2E v1 の受け入れ条件（R-1〜R-5）が落ちない | 3 経路 / 4 イベント smoke 通過 |
| G-E2E-2 | `L2_ENABLE_RAG=true/false` で切り替えられる | env 切り替えで両方動作確認 |
| G-E2E-3 | seed corpus に入れた内容について、RAG on 時に知識反映された応答が返る | 手動 + semantic smoke |
| G-E2E-4 | retrieval の有無と所要時間が LangSmith / ローカルログから追える | LangSmith metadata / `logs/` |

---

## 前提・必要リソース

Real E2E v1 の必要リソースに加えて:

| リソース | 用途 |
|---------|------|
| Embedding モデル（OpenAI or ローカル） | seed corpus のベクトル化 |
| seed corpus（6〜30 文書） | `aibyss-workspace/docs/kb/` |

---

## P0 — RAG デバッグ前の足場固め

### semantic smoke WAV

440Hz サイン波ではなく、短い実発話 WAV を 1 本用意する。

```powershell
# 期待 STT 結果をざっくり一致で検証
uv run python -m lab_lounge.emitter --audio-file samples/test_greeting.wav --stream-id semantic-smoke
```

成果物: `samples/test_greeting.wav` + smoke script 更新

### TTS 既定路線を WAV 寄せ

- real-e2e / mic の手順では `voicevox` を標準扱いにする
- `edge-tts` は「再生なし or 変換あり」の扱いを明記
- README に TTS プロバイダの選択基準を追記

### silence threshold 校正導線

```powershell
# 環境の背景ノイズを測定し、推奨閾値を出力
uv run python scripts/calibrate_silence.py
```

成果物: `scripts/calibrate_silence.py` + README 手順

---

## P1 — 最小知識ベースの整備

### 配置ルール

```
aibyss-workspace/docs/kb/   ← 真実源（正本）
aibyss-lab-lounge/data/index/ ← 実行用 index（ビルド生成物）
```

workspace は港として共通ドキュメントの真実源。L2 はその内容を実行時に読む側。

### seed corpus（初期候補）

| ファイル | 内容 |
|---------|------|
| `think_ai_lab.md` | ラボ全体の説明、活動方針、メンバー |
| `lab_lounge.md` | L2 の責務、会話パイプライン、フォールバック設計 |
| `coral_chronicle.md` | C2 の責務、RAW/NOTE 二層構造、タイムライン |
| `nautilus_v2.md` | V2 の責務、HUD、モデレーション段階制御 |
| `ai_agents.md` | AITuber キャラクター概要（ミミ/ちさめ/さくら） |
| `aibyss_suite_overview.md` | Suite 全体像、データフロー、Event Envelope |

---

## P2 — L2 への最小 RAG 統合

### 新規ファイル

```
src/lab_lounge/
  retriever.py    ← Retriever interface（抽象化。将来 C2 差し替え可能）
  kb_loader.py    ← Markdown 読み込み + チャンク化

scripts/
  build_index.py  ← seed docs → index 生成
```

### Pipeline 拡張

```
Before: STT → LLM → TTS
After:  STT → Retrieve(optional) → LLM → TTS
```

Retrieve ステップは `L2_ENABLE_RAG=true` のときだけ実行。
false のとき、または Retrieve が timeout / error のときは、従来どおり LLM に直接渡す。

### Feature Flags

```env
L2_ENABLE_RAG=false        # RAG の有効/無効
L2_RAG_TOP_K=3             # 取得する文書数
L2_KB_PATH=./data/index    # index の配置パス
```

### このスプリントでの制約（意図的に省く）

- query rewrite なし
- STT で得たテキストをそのまま query
- top-k 固定
- timeout / error 時は非 RAG で継続（fallback）

---

## P3 — 観測と中間ログ

### LangSmith metadata に追加するフィールド

| フィールド | 型 | 説明 |
|-----------|---|------|
| `rag_used` | bool | RAG を使ったかどうか |
| `retrieval_latency_ms` | int | 検索にかかった時間 |
| `retrieved_doc_count` | int | 取得した文書数 |
| `retrieved_doc_ids` | list[str] | 取得した文書の ID リスト |
| `answer_mode` | str | `grounded` or `fallback` |

### ローカル debug artifacts

```
logs/
  stt_output.json      ← STT 結果
  retrieval.json       ← 検索結果（doc_ids, scores, latency）
  llm_prompt.txt       ← LLM に渡したプロンプト全文
  llm_response.txt     ← LLM の応答全文
```

### 方針

公開イベントは 4 件のまま。`llm.final.payload` かメタデータ側に grounding 情報を載せる。

---

## P4 — runbook / smoke / テスト

### 新規追加

| ファイル | 内容 |
|---------|------|
| `docs/plan/grounded-e2e.md` | 本ファイル |
| `scripts/smoke-grounded-e2e.ps1` | 自動確認スクリプト |
| `tests/test_retriever.py` | Retriever ユニットテスト |
| `tests/test_rag_pipeline.py` | RAG パイプライン統合テスト |

### テスト観点

- Retriever 単体: index からの検索が動く
- fallback: RAG 失敗時に非 RAG で LLM 応答が返る
- on/off regression: `L2_ENABLE_RAG=false` で既存パイプラインが壊れない
- 3 経路: text / audio-file / mic すべてで RAG on/off が動く

### workspace README 更新

真実源テーブルに本ファイルを追加:

```
| Grounded E2E スプリント計画 | docs/plan/grounded-e2e.md |
```

---

## 成功判定まとめ

| # | 確認内容 | コマンド | 期待 |
|---|---------|---------|------|
| G-E2E-1 | Real E2E v1 regression | `smoke-real-e2e.ps1` | 全 PASS |
| G-E2E-2 | RAG on/off 切り替え | env 変更 → emitter 実行 | 両方で応答が返る |
| G-E2E-3 | 知識反映 | seed corpus の内容について質問 | 関連知識が応答に含まれる |
| G-E2E-4 | 観測 | LangSmith + `logs/` | rag_used / latency / doc_ids が記録 |

---

## 推奨実施順

1. semantic smoke — 海図を描く
2. seed corpus — 知識を置く
3. build_index — 索引を作る
4. retriever 統合 — パイプラインに繋ぐ
5. observability — 見える化
6. grounded-e2e runbook — 手順を固める

---

## 今スプリントでは後回し

- `retrieval.done` の公開イベント化
- C2 ネイティブ embedding / NOTE / index 実装
- VAD / push-to-talk
- マルチエージェント協調
- UI 演出の磨き込み
- 長期記憶

---

## 関連ドキュメント

| ドキュメント | 場所 |
|------------|------|
| Walking Skeleton 計画 | `docs/plan/walking-skeleton.md` |
| Real E2E 手順 | `docs/plan/real-e2e.md` |
| システム設計 | `docs/design/system.md` |
| Lab-Lounge 詳細設計 | `docs/design/lab-lounge.md` |
| Event Envelope スキーマ | `specs/event-envelope-0.1.schema.json` |
