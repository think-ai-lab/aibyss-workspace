# Sprint Context — Grounded E2E v1 引き継ぎメモ

> このファイルは claude.ai チャットで行ったスプリント計画会議の判断経緯と背景情報をまとめたものです。
> 開発時の意思決定の「なぜ」を参照するために使ってください。
> 作成日: 2026-03-22

---

## 経緯

### 完了済み: Real E2E v1

Walking Skeleton（Step 1〜6）で全サービス間のイベントフローを疎通させた後、
Phase 1〜5 で real STT / real LLM / real TTS / LangSmith observability / マイク入力を実装した。

3 つの入力経路（テキスト / audio-file / マイク）と 4 イベント（utterance.final / llm.final / tts.done / hud.caption）が
すべて動作することが確認済み。

### 次スプリントの選定理由

添付ドキュメントに基づく設計レビューでの判断:

1. **L2 の設計上、会話パイプラインの次の自然な伸び先は RAG**
   - `STT → (RAG) → LLM → TTS` のパイプラインに 1 段足す形
2. **workspace の全体像では C2 が将来 NOTE / Index / Derivers を持つ前提**だが、今の C2 実装は RAW 保存と timeline が中心
   - → 今スプリントの RAG は L2 ローカル実装で先に成立させる
   - → 将来 C2 側へ差し替えられるように Retriever だけ抽象化
3. **edge-tts の MP3 再生と L2_SILENCE_THRESHOLD 調整が小さな岩礁として残っている**
   - → P0 で足場固めとして対処する

---

## 重要な設計判断

### 公開イベント契約を変えない理由

現行の runbook と smoke は 4 イベント前提でそろっている。
`retrieval.done` を新しい公開イベントとして増やすと:

- C2 の timeline 件数が変わる（4 → 5）
- 既存の smoke-real-e2e.ps1 が壊れる
- V2 側の Consumer にも影響が出うる

代わりに `llm.final.payload` のメタデータと LangSmith / debug logs で
retrieval を見える化する方が、既存の受け入れ条件を崩さずに進められる。

将来的に `retrieval.done` を公開イベント化するかは、次スプリント以降の判断。

### L2 ローカル RAG にする理由

C2 は append-only RAW の正史を担うサービス。
embedding / index / 検索 API を C2 に実装するのは妥当だが、
今スプリントでは C2 の責務拡張まで手を広げると:

- C2 に新しい API エンドポイントが必要
- L2 → C2 の HTTP 呼び出しが増える（レイテンシ影響）
- C2 のテストスコープが大幅に広がる

L2 ローカルの index ファイルに対して検索する形なら:

- C2 への依存なしで RAG が動く
- ネットワーク遅延なし
- Retriever interface を抽象化しておけば、将来 C2 に差し替え可能

### fallback 設計の理由

ライブ配信中に RAG の index が壊れたり、embedding API が遅延した場合、
会話が止まることは許容できない（L2 の設計思想: 止めずに・速く・安定して）。

- RAG 失敗 → 非 RAG で LLM に直接渡す
- answer_mode を `grounded` / `fallback` で記録する
- 事後に LangSmith で fallback 率を確認できるようにする

---

## seed corpus の設計判断

### 配置の分離

```
aibyss-workspace/docs/kb/   ← 真実源（正本。git 管理）
aibyss-lab-lounge/data/index/ ← ビルド生成物（.gitignore 対象）
```

理由:
- workspace は「港」として共通ドキュメントの真実源を担う
- L2 は実行時に index を読むだけ
- index のビルドは `scripts/build_index.py` で再現可能
- seed corpus の更新は workspace 側で行い、L2 は `build_index` を再実行するだけ

### corpus の初期サイズ

10〜30 文書で十分。理由:

- まず RAG パイプラインが「動く」ことを確認するのが目的
- 文書数が多いと embedding コストと index ビルド時間が増える
- 少数でも「seed corpus の内容が応答に反映される」ことが確認できれば完了条件を満たす

---

## 既存の残課題（小さな岩礁）

### edge-tts の MP3 再生

edge-tts は MP3 を出力するが、一部環境で再生に問題がある。
今スプリントでは voicevox（WAV 出力）を標準扱いにし、
edge-tts は「再生なし or WAV 変換あり」の扱いを README に明記する。

### L2_SILENCE_THRESHOLD

環境によって適正値が異なる。
「環境別の目安値」をハードコードするのではなく、
`scripts/calibrate_silence.py` で「測って決める手順」を用意する。

---

## Notion 側の状況

以下のページが Notion に作成・更新済み:

| ページ | 状態 |
|--------|------|
| A.I.byss Suite（トップ） | ステータスに「🟡 Grounded E2E v1」追加 |
| 開発進捗 — Walking Skeleton & Real E2E | 次スプリントセクション追加 |
| Sprint: Grounded E2E v1 — Minimal RAG Integration | 新規作成（計画ページ） |
| Lab-Lounge | RAG 行を「🟡 現行スプリント」に更新 |
| Coral-Chronicle | 実装ステータス追記済み |
| Nautilus-V2 | 実装ステータス追記済み |

---

## ファイル配置ガイド

このドキュメントと一緒に生成されたファイルの配置先:

```
aibyss-workspace/
  CLAUDE.md                        ← プロジェクトルートに配置
  docs/plan/grounded-e2e.md        ← スプリント計画（真実源）
  docs/handoff/sprint-context.md   ← このファイル（背景情報）
```

各リポジトリにも `CLAUDE.md` を配置する場合は、
そのリポ固有の情報（起動方法、テスト実行、ディレクトリ構成）を記載し、
共通情報は workspace の `CLAUDE.md` を参照する形が望ましい。
