# Architecture — A.I.byss Suite

> v0.2 (2026-05-25) — Walking Skeleton 〜 Axis A〜D 〜 Phase 0.5 系列の実装状況に合わせて更新。
> 2026-11-20: 失敗の知らせ `system.degraded` と、V2 が `/status` へ配る `hud.degraded` をイベントの表へ追記。
> 2026-12-25: `system.degraded` に声の道の不調の 3 種（`voice_*`）を追記。この 3 種は、当たるキャラの status の吹き出しにも出す。
> 2026-12-31: L2 の声の一覧に irodori-TTS を足し、ツールの書き方をいまの形に直した。
> 全体像の編集可能な図: [`diagrams/aibyss-suite-integration.drawio`](diagrams/aibyss-suite-integration.drawio) ・
> 一発話のイベントライフサイクル: [`diagrams/event-lifecycle.drawio`](diagrams/event-lifecycle.drawio)

---

## 1. 全体像

A.I.byss Suite は、音声対話型 AI（AITuber 配信）のためのツール群です。
**Lab Lounge (L2)** が runtime の中心として動作し、**Event Bus（Redis Streams）** 経由で
**Coral Chronicle (C2)** に正史を残し、**Nautilus V2 (V2)** が HUD を描画します。

※ 音声そのもの（PCM/WAV 等）はイベントに載せず、OS の音声デバイス / ファイル参照など
**別経路（out-of-band）** で扱います。イベントには `audio_url` 等の参照のみが載ります。

```mermaid
flowchart TD
    U["User（発話 / テキスト）"] --> L2["Lab Lounge (L2)<br/>STT → ルーティング → LLM → TTS<br/>挙手/Dispatcher・ツール・CharacterStatusManager"]
    L2 -->|OBS WebSocket（pose/emotion）| OBS["OBS Studio（立ち絵）"]
    L2 -->|XADD events| BUS["Event Bus — Redis Streams<br/>aibyss:events"]
    L2 -.->|HTTP GET /retrieve（RAG 参照）| C2
    BUS -->|XREADGROUP cg-c2| C2["Coral Chronicle (C2)<br/>raw_events（append-only）+ embeddings / vec<br/>意味検索 / timeline / RAG"]
    BUS -->|XREADGROUP cg-v2| V2["Nautilus V2 (V2)<br/>tts.done → hud.caption<br/>WebSocket /ws で broadcast"]
    V2 -->|XADD hud.caption| BUS
    V2 -->|WebSocket| BR["Browser / OBS overlay<br/>（8 sources + dashboard）"]
```

---

## 2. サービス責務

| 識別子 | リポジトリ | 主な責務 |
|--------|-----------|---------|
| **L2** | `aibyss-lab-lounge` | 音声/テキスト入力・STT・キャラクター ルーティング・LLM 推論（OpenAI/Gemini/Anthropic）・TTS 合成（irodori-TTS/VOICEVOX/VOICEPEAK/Edge）・ツール（記憶の検索、Web 検索、ほかのキャラへの相談）・挙手制自発介入（Dispatcher）・CharacterStatusManager・OBS 立ち絵連携・イベント発行（runtime 中心） |
| **C2** | `aibyss-coral-chronicle` | Event ingest・append-only RAW 永続化（正史 / `stream_idx` 採番）・意味検索（sqlite-vec + Voyage AI）・Embedding Deriver・`/timeline`・`/retrieve`・`/retrieve/recent`（L2 への RAG 提供） |
| **V2** | `aibyss-nautilus-v2` | Event Bus 購読・`tts.done` から `hud.caption` 生成・OBS overlay（字幕 / 吹き出し / キャラ状態）への WebSocket broadcast・`system.degraded` を `/status` の劣化の帯へ（`hud.degraded`）。【将来構想】コメント潮流分析・モデレーション |

> **Coral Chronicle RAW store** は独立したサービスではなく、C2 内部の append-only ストレージ層です。
> `stream_idx`（全体順序キー）は C2 が採番する専権フィールドで、L2/V2 は Envelope に含めません（G-1）。

---

## 3. イベントフロー（典型的な一発話）

「発話→検索→応答→読み上げ→字幕」の最小ターンを、イベントの観点で表します。
（詳細な時系列は [`diagrams/event-lifecycle.drawio`](diagrams/event-lifecycle.drawio) 参照）

```mermaid
sequenceDiagram
    actor U as User
    participant L2 as Lab Lounge
    participant Bus as Redis Streams
    participant C2 as Coral Chronicle
    participant V2 as Nautilus V2
    participant BR as Browser / OBS
    U->>L2: 発話（音声 / out-of-band）
    L2->>Bus: utterance.final
    Bus->>C2: RAW append（stream_idx 採番）
    Bus->>V2: 購読
    L2->>C2: GET /retrieve（RAG 参照、必要時）
    C2-->>L2: results
    L2->>Bus: llm.final（進捗は bubble.update / character.status.update）
    Bus->>C2: RAW append
    Bus->>V2: 購読 → WebSocket で吹き出し・状態更新
    L2->>Bus: tts.done（音声は out-of-band、立ち絵は OBS WebSocket）
    Bus->>C2: RAW append
    Bus->>V2: buildHudCaption()
    V2->>Bus: hud.caption
    Bus->>C2: RAW append
    V2->>BR: WebSocket /ws（字幕表示）
```

### イベント taxonomy（現行）

| type | source | consumer | 用途 |
|------|--------|----------|------|
| `utterance.final` | lab-lounge | C2 | STT 確定テキスト |
| `llm.final` | lab-lounge | C2 | LLM 応答（model / token / RAG メタ / character） |
| `tts.done` | lab-lounge | C2 / V2 | 音声合成完了（audio_url / duration / voice） |
| `bubble.update` | lab-lounge | V2 | OBS 吹き出し（category: speech_status / speech_content / raisehand） |
| `character.status.update` | lab-lounge | V2 | キャラ内部状態 7 値（READY/THINKING/TOOL_CALLING/RAISEHAND/RAISEHAND_PROGRESSING/RAISEHAND_READY/TALKING） |
| `dispatcher.queue.update` / `dispatcher.handraise.update` | lab-lounge | V2 | 挙手・キュー状態（運用デバッグ HUD） |
| `system.degraded` | lab-lounge | V2 / C2 | LLM・TTS・OBS などの失敗の知らせ（`kind` / `count` / `model` / `status`。`count: 0` は回復）。V2 が `/status` の赤い帯に出し（声の 3 種は、当たるキャラの status の吹き出しにも）、C2 は他のイベントと同じく保存する |
| `hud.caption` | nautilus-v2 | C2 | 字幕表示用（tts.done / bubble.update から生成・スキーマ検証 G-6） |
| `hud.degraded` | nautilus-v2 | ブラウザ（`/status`・`/bubble/status/*`） | V2 が `system.degraded` を種類ごとにまとめた一覧。**V2 → ブラウザの WebSocket だけで流れ、Redis にも C2 にも行かない（Event Envelope でもない）** |

**補足**
- L2 は各ステップでレイテンシ等を計測でき、`llm.final.payload` に `retrieval_latency_ms` 等を載せます。
- C2 は RAW 保存後、`utterance.final` / `llm.final` を対象に Embedding Deriver が非同期で埋め込みを生成します。
- V2 は購読が基本ですが、`hud.caption` を発行し直す（C2 にも字幕履歴が残る）点が v0.1 から確定しました。
- `system.degraded` の `kind` は 13 種（`router_none` / `filler_none` / `agent_fallback` / `collab_error` / `empty_response` / `refusal` / `tts_error` / `pipeline_error` / `publish_fail` / `obs_disconnected` / `voice_studio_down` / `voice_sender_down` / `voice_studio_missed`）で、`count` は連続の回数です。
  `voice_*` の 3 種は声の道の不調で、`model` にはモデル ID ではなく、道や声のキー（`irodori_vd`、`voicevox`、`chisame` など）が入ります。
  L2 は 0→1 と回復（`count: 0`）をすぐ送り、続く間は同じ種類を 30 秒に 1 回までに抑え、続いている種類は 60 秒ごとに送り直します。payload は `kind` / `count` / `model` / `status` の 4 項目だけで、例外の本文や URL は載せません。
  例: [`system.degraded.json`](../specs/examples/system.degraded.json)（続いている形）・[`system.degraded.recovered.json`](../specs/examples/system.degraded.recovered.json)（回復の形）。
- V2 は `system.degraded` を種類ごとの最新の状態にまとめます（`count: 0` で消し、180 秒更新がなければ消す）。状態が変わるたびに `hud.degraded`（`{ "type": "hud.degraded", "active": [ { kind, count, model, status } ] }`）を `/ws` の全員へ配り、接続した直後にも今の状態を 1 回送ります。
  開発者向けの `/status` は、全種類を赤い帯に描きます。OBS に映る側は声の 3 種だけを、当たるキャラの `/bubble/status/*` の吹き出しに赤く出します（オクタメイドは `voice_sender_down`、ミミ様・ちさめさん・さくらさんは `voice_studio_down` と自分の `voice_studio_missed`）。ほかの種類は `/bubble/*` に出さず、`/` はどの種類も出しません。

---

## 4. Event Envelope

全イベントは [`../specs/event-envelope-0.1.schema.json`](../specs/event-envelope-0.1.schema.json) のスキーマに準拠します。

v0.1 スキーマの要点：
- `event_id` は **UUID (v4/v7) または ULID**（`oneOf` で両形式を許容）
- `source` は **文字列**（送信元サービス識別子。例: `lab-lounge` / `nautilus-v2`）
- `links` は **UUID または ULID の配列**（関連 event_id。重複不可）
- エンベロープ直下は `additionalProperties: false`（未定義キーは受け付けない）
- `payload` は type ごとに自由（open-ended）。新フィールド追加でスキーマ改訂は不要

```jsonc
{
  "ver": "0.1",
  "event_id": "3fa85f64-5717-4562-b3fc-2c963f66afa6", // UUID
  "ts": "2026-05-25T10:00:01.123Z",                  // ISO 8601 / UTC
  "stream_id": "stream-voice-001",
  "session_id": "sess-20260525-abc",
  "trace_id": "4bf92f35-77b3-4da6-a3ce-929d0e0e4736", // UUID
  "type": "utterance.final",                         // <domain>.<action> 形式
  "source": "lab-lounge",
  "payload": { /* type ごとに異なる */ },

  "seq": 1,                                          // 任意: 0以上の整数（publisher ローカル）
  "links": ["b2c1f1a6-3d38-4b0b-9d7a-0fd1a7d3b0dd"]  // 任意: 因果リンク
}
```

**seq / 全体順序の運用メモ**
- `seq` は「publisher（source）側の補助番号」です。**システム全体の並びには使いません**。
- 全体順序は C2 が採番する `stream_idx` を基準にします（Event Bus は順不同になりうるため）。

サンプル → [`../specs/examples/`](../specs/examples/) ／ 詳細設計 → [`./design/`](./design/)

---

## 5. サービス間通信方針

| 種別 | 用途 | 手段 |
|------|------|------|
| 非同期イベント | サービス間の状態遷移・通知 | **Event Bus = Redis Streams**（`aibyss:events`、Consumer Group `cg-c2` / `cg-v2`） |
| 同期 API | RAG 参照・タイムライン取得 | **REST / HTTP**（L2 → C2 の `GET /retrieve`・`/retrieve/recent`・`/timeline`） |
| HUD 配信 | 字幕・吹き出し・キャラ状態・劣化の帯のブラウザ反映 | **WebSocket**（V2 → ブラウザ overlay、`/ws`。旧 SSE は Phase 0.5-L で廃止） |
| 立ち絵制御 | キャラの pose/emotion 切替 | **OBS WebSocket**（L2 → OBS Studio） |
| バルク転送 | 音声ファイル・実験データ | out-of-band（現状はローカルファイル参照。将来: オブジェクトストレージ） |

> Redis は `aibyss-workspace/docker-compose.yml` で起動します（AOF 永続化、ポート 6379）。

---

## 6. 未決事項 (TBD)

- `trace_id` を W3C Trace Context（traceparent）へ揃える（G-7）
- 認証・認可の境界設計
- マルチテナント / セッション分離の方針
- Coral Chronicle RAW の保持期間ポリシー
- バルク転送のオブジェクトストレージ（S3 / MinIO 等）導入
- Nautilus V2 のコメント潮流分析・モデレーション（`highlight.*` / `mod.*` イベント）の payload 設計
- v0.2 以降の Envelope 拡張案: `source` を object 化 / `links` を役割付き（parent/caused_by/related）へ
