# A.I.byss Suite — 全体概要

A.I.byss Suite（アビス・スイート）は、AITuber と話しながら配信するための道具のまとまり。Think-AI Lab. が自分で作り、配信で使っている。3 つのサービスが、それぞれ独立して動き、つなぐと 1 つの配信の仕組みになる。

## サービス構成

| サービス | 識別子 | 役割 |
|---------|--------|------|
| **Lab-Lounge** | L2 | 会話ランタイム。声を聞き、だれが答えるかを決め、考えて、声で話す |
| **Coral Chronicle** | C2 | 歴史書。会話の出来事を残し、あとから探せるようにする |
| **Nautilus V2** | V2 | 観測器。字幕、吹き出し、キャラクターの様子を配信画面に映す |

## 1 回の会話の流れ

1. ルカがマイクで話す。L2 は声をずっと聞いていて、話し終わりを見つけると、配信しているパソコンの中で文字にする（STT）
2. 名前を呼ばれたか、話に出ただけか、だれかが手を挙げたいかを、小さくて速い AI が見分ける
3. 呼ばれたキャラクターの AI（LLM）が答えを考える。必要なら、前の会話やラボの資料を探し（RAG）、ほかのキャラクターに相談する
4. 考えている間は、「えーっと」のような短いひとこと（フィラー）を先に話す
5. 答えを声にして（TTS）、立ち絵の表情と一緒に流す。V2 が字幕を出し、C2 が記録に残す

## データフロー

```
マイク ──► L2 ──(出来事を流す: XADD)──► Redis Streams ──► C2（残す / 正史）
           ▲                              │
           └──(前の会話を探す: HTTP)── C2   └──► V2 ──(WebSocket)──► OBS の画面
```

## イベントフロー

1 往復の会話で流れる主なイベント:

```
utterance.final → llm.final → tts.done → hud.caption
 (L2: 発行)      (L2: 発行)  (L2: 発行)  (V2: 発行)
```

ほかに、吹き出し（`bubble.update`）、キャラクターの様子（`character.status.update`）、失敗の知らせ（`system.degraded`）も流れる。

## Event Envelope（v0.1）

すべてのイベントは以下の共通フォーマットで発行される:

```json
{
  "ver": "0.1",
  "event_id": "<UUID>",
  "ts": "<ISO 8601 UTC>",
  "stream_id": "<配信/音声ストリーム識別子>",
  "session_id": "<セッション識別子>",
  "trace_id": "<W3C Trace Context 推奨>",
  "type": "<domain>.<action>",
  "source": "<送信元サービス識別子>",
  "payload": {},
  "seq": 1,
  "links": ["<event_id>"]
}
```

- `event_id`: UUID v4。イベントの一意識別子。重複排除に使用。
- `stream_id`: 配信セッション単位の識別子。タイムライン取得に使用。
- `links`: 因果関係を持つ先行イベントの `event_id` リスト。
- `seq`: 1 往復の中の順番（L2 は、聞き取った文が 0、答えの文が 1、声が 2）。全体順序には使わない。

## 技術スタック

| サービス | 言語 / ランタイム | 主要依存 |
|---------|---------------|---------|
| L2 | Python 3.12+ / uv | LangGraph, LangChain, faster-whisper, Irodori-TTS, VOICEVOX, Redis |
| C2 | Python 3.11+ / uv | FastAPI, SQLite, sqlite-vec, Voyage AI, Redis |
| V2 | Node.js 24+ / TypeScript / pnpm | WebSocket, AJV v8, Redis |
| インフラ | Docker Compose | Redis 7.4 |

## Guardrails（設計上の制約）

| # | 内容 |
|---|------|
| G-1 | `stream_idx` は C2 の専権事項。L2/V2 が付与しない |
| G-2 | `POST /events` は正規経路ではない。正規は Redis Streams XADD のみ |
| G-3 | `seq` を全体ソートキーに使わない。配信（`stream_id`）の中の順序は `stream_idx` |

## まだ無いもの（これから作る）

- YouTube のコメントを取り込んで見張る仕組み（V2）。今は、ルカがコメントを読み上げて AITuber に伝える
- ゲームの画面を AITuber が見る仕組み。今は、ルカが言葉で説明する
- 記録から要約やメモを自動で作る仕組み（C2）

## ソースコードの公開

ソースコードは GitHub の think-ai-lab（https://github.com/think-ai-lab）で公開している。コードのライセンスは Apache License 2.0。キャラクターの設定、名称、画像、声の設定は、参考として見られるようにしているだけで、再利用は許可していない。API キーなどの秘密の値は公開していない。

## 起動のしかた

`aibyss-workspace` の `scripts\aibyss.ps1 start` で、Redis、VOICEVOX、C2、V2 をまとめて起動する。声のサーバー（Irodori-TTS）は `-Irodori` を付ける。会話の本体（L2）は、そのあとに起動する。
