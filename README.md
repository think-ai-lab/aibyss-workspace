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
| **V2** | [aibyss-nautilus-v2](../aibyss-nautilus-v2) | 観測器 | 字幕・吹き出し・キャラ状態の HUD overlay（OBS / WebSocket）【実装済】／コメント潮流分析・モデレーション・反省会/企画サポート【将来構想】 |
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
| `system.degraded` | lab-lounge | V2 / C2 | LLM・TTS・OBS などの失敗の知らせ（`count: 0` は回復）→ V2 が `/status` の赤い帯に出す（声の不調は、当たるキャラの status の吹き出しにも）。C2 は保存 |
| `hud.caption` | nautilus-v2 | C2 | 字幕表示用（tts.done / bubble.update から生成） |
| `hud.degraded` | nautilus-v2 | ブラウザ（`/status`・`/bubble/status/*`） | `system.degraded` を種類ごとにまとめた一覧。WebSocket だけで流れ、Redis には流れない |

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
| [`scripts/`](scripts/) | **起動・状態確認・点検のコマンド**（`aibyss.ps1`, `check-all.ps1`, スモークテスト、Redis の再起動のドリル。判定の部品は `lib/`、そのテストは `tests/`） |

---

## 港の制御卓（起動・状態確認・点検）

Suite の起動と点検は `scripts/` のコマンドで行います。`start`, `stop`, `observe`, スモークテスト, `check-all` は、成否を**終了コード**で返します。緑の表示を信じて配信に入り、無音で初めて気づく、という事故を防ぐためです。`observe` は、LangSmith の記録を取れなかったときに `exit 1` で終わります（root run を取れなければレポートを書かず、子の run だけ取れなければ、欠けていると書いたレポートを残します）。`status` は表示だけで、成否を終了コードでは返しません（いつも `exit 0`）。

### 前提

| 必要なもの | 用途 | 備考 |
|---|---|---|
| [PowerShell 7.5 以上](https://learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows)（`pwsh`） | 全スクリプト | Windows PowerShell 5.1 では動きません（BOM のない UTF-8 の `.ps1` を読めないため）。7.4 以前では、`aibyss.ps1`, `start-services.ps1`, `stop-services.ps1`, `status.ps1`, スモーク, `check-all` と L2, C2, V2 の run スクリプトが、先頭の `#Requires` で止まります（run スクリプトとスモークは空文字の環境変数を使い、7.4 以前では作れないため）。`winget install Microsoft.PowerShell` で入ります |
| Docker Desktop | Redis / VOICEVOX | 動いていないと `start` は即 `exit 1` になります |
| uv / pnpm / Node.js | 各サービスとテスト | Node.js の版は V2 の `package.json` の `engines` に従います |

### 起動する — `aibyss.ps1 start`

```powershell
.\scripts\aibyss.ps1 start               # dev で起動（既定）
.\scripts\aibyss.ps1 start prod          # prod で起動
.\scripts\aibyss.ps1 start dev -Irodori  # irodori-TTS サイドカーも起動（GPU）
.\scripts\aibyss.ps1 start -DryRun       # 何も変えずに、手順と判定だけを表示
```

Redis → VOICEVOX → C2 → V2 の順に起動して、本当に動いているかを確かめます。L2（`run_loop`）は対話的なので、案内に出る `l2-start-dev.bat` / `l2-start-prod.bat` で別途起動します。本物の声を使う設定（L2 の `L2_USE_REAL_TTS=true`）では、L2 の起動前の点検が全員の声を 1 回ずつ実際に作ります。irodori が立っていないと L2 の起動が止まるので、`-Irodori` を付けて先に立てておきます。

| 確かめること | 失敗の扱い |
|---|---|
| `docker info` が応答する | 即 `exit 1`（一覧に Docker と Redis） |
| Redis: 毎回 `docker compose up -d --wait --wait-timeout 60 redis` | 即 `exit 1`（C2 や V2 の窓を開かない） |
| VOICEVOX: `/version` が固定版（ポートが開いていても版を見る） | 一覧に積む |
| C2 / V2: run スクリプトと、そのモードの環境ファイル（dev は `.env.dev`、prod は `.env`）がある。動いているプロセスを見るより先に確かめる | なければ窓を開かず一覧に積む（`.env.dev` がないと dev の設定は `.env` の値へ読み替わるので、動いている prod をスキップしない） |
| C2 / V2: そのモードの `REDIS_STREAM_KEY` の値が、run スクリプトの拒否する値でない（dev は未設定、空、`aibyss:events`。prod は空、`aibyss:events-dev`。独自のストリーム名は通す） | 窓を開かず、動いているプロセスも見ずに一覧に積む（直す環境ファイルを添える） |
| C2 / V2: `/health` が 200 で、読んでいるストリーム（`stream`）がそのモードの設定と同じ。起動済みでスキップするのもこのときだけ | listen 中で 503 か別のストリームなら窓を開かず一覧に積む |
| 認証のないポート（6379, 15021, C2 の dev と prod）が `127.0.0.1` へ繋がり、LAN 側のアドレスへは繋がらない | 一覧に積む（Docker の分は `docker ps` の Ports も見る）。LAN 側のアドレスが見つからなければ、黄色で「LAN の確認なし」と出す |
| V2 のポートも同じ（`V2_HUD_HOST` が未指定か loopback の値のとき。`0.0.0.0` などの LAN へ出す指定なら確認から外す） | 一覧に積む |

C2 と V2 のポートの既定は 8101（C2 の dev）, 8100（C2 の prod）, 3200（V2）です。`.env` などに `C2_API_PORT`, `V2_HUD_PORT` を書くと、`start`, `stop`, `status` も同じ値を見ます。読む順は各サービスの run スクリプトと同じで、dev は `.env.dev` > `.env` > プロセスの環境変数、prod は `.env` > プロセスの環境変数です。そのモードで使う値をポート番号として読めないときは、何かを動かす前に一覧に積みます。使わないモードの値（`start prod` のときの `.env.dev` など）は、黄色で知らせて続けます。C2 のポートが読めないときは、その C2 のポートが LAN へ出ていないかの確認を省き、省いたことを黄色で出します。

**dev と prod を切り替えるときは、先に `aibyss stop` で止めます。** L2 は `aibyss stop` では止まらないので、その前に L2 の窓を Ctrl+C で止めます。V2 は dev と prod で同じポートを使うので、dev の V2 が残ったまま prod を起動すると、`/health` は 200 なのに本番の字幕と bubble が出ません。`start` はこの状態を見つけると次のように止まります。

```text
[FAIL] V2: port 3200 は aibyss:events-dev を読んでいます (期待: aibyss:events)。別のモードで動いています
       aibyss stop で止めてから流し直してください
```

失敗は集計して最後に赤い一覧で出します。起動の失敗には、Windows の除外ポートレンジ（`netsh int ipv4 show excludedportrange protocol=tcp`）の該当行を添えます。

```text
════════════════════════════════════════════════════════════
 起動できていません (2 件)
════════════════════════════════════════════════════════════
[FAIL] C2: port 8101 は listen 中ですが /health が 200 ではありません (HTTP 503 status=degraded stream=aibyss:events-dev reason=consumer_stale last_read_age_sec=12.3)
       動いているプロセスを止めてから流し直してください (aibyss stop)
[FAIL] VOICEVOX: docker run が失敗しました (exit 125)
       port 15021 は Windows の除外レンジに入っています (excludedportrange: 15000       15099)
```

| 終了コード | 意味 |
|---|---|
| 0 | 失敗 0 件（`-DryRun` なら、問題が見つからなかった） |
| 1 | 失敗あり。赤い一覧を見る |

Stream Deck やダブルクリック用に `scripts/aibyss-start-dev.bat`, `aibyss-start-prod.bat`, `aibyss-stop.bat` があります。呼び出し元が窓を隠していても新しい窓で開き、終わっても閉じないので、赤い一覧を読めます。

bat には次のオプションが固定で付いています。

| bat | 流すコマンド | 気をつけること |
|---|---|---|
| `aibyss-start-dev.bat` | `aibyss.ps1 start dev -Irodori` | irodori-TTS がない環境では 180 秒待ってから `[FAIL] irodori-TTS` になります。その場合は `aibyss.ps1 start dev` を直接使います |
| `aibyss-start-prod.bat` | `aibyss.ps1 start prod -Irodori` | 同上（`aibyss.ps1 start prod`） |
| `aibyss-stop.bat` | `aibyss.ps1 stop -StopRedis` | Redis も止めます |

### 止める — `aibyss.ps1 stop`

```powershell
.\scripts\aibyss.ps1 stop              # C2 / V2 / irodori-TTS / VOICEVOX を止める（Redis は残す）
.\scripts\aibyss.ps1 stop -StopRedis   # Redis も止める
```

dev と prod の両方の設定のポートを見て、持ち主が Suite のサービス（C2, V2, irodori-TTS）だと確かめてから止めます。確かめるのはプロセスの名前（`python.exe`, `uv.exe`, `uvicorn.exe`, `node.exe`）とコマンドラインです。止まったかどうかは TCP 接続で確かめ、ポートが閉じるまでは止まったと言いません（`Get-NetTCPConnection` などの一覧は listener を返さないことがあるので、誰を止めるかを探すためだけに読みます）。

- **別のプログラムは止めません。** ポートの持ち主が Suite のサービスでなければ、止めずに名前と PID を赤い一覧に出します。コマンドラインを読めないプロセス（管理者の窓で動かしているものなど）も同じです。
- **設定の外で動いていたサービスも止めます。** `C2_API_PORT`, `V2_HUD_PORT`, `V2_HUD_HOST` を書き換える前に起動したものや、シェルの環境変数だけで変えて起動したものは、今の設定のポートでは見つかりません。ポートの処理の後でコマンドラインで探し、3 秒待っても残っているものを止めて、名前と PID を出します（親のプロセスは子の後を追って終わるので、待っている間に消えたものは止めません）。止まらなければ赤い一覧に出します。
- **L2（`run_loop`）は止めません。** 対話的に別の窓で動かすものなので、動いていれば黄色で知らせます（終了コードは変わりません）。dev と prod を切り替えるときは、L2 の窓で Ctrl+C して止めてください。
- **`stop` を流している窓は閉じません。** 残っているサービスの窓は閉じますが、流している窓とその親の窓は、黄色で知らせて残します。

| 終了コード | 意味 |
|---|---|
| 0 | 全部止まった（もともと止まっていたものを含む）。`-StopRedis` なしの Redis と L2 は動いたまま |
| 1 | 止められないものか、別のプログラムが使っているポートがある。赤い一覧を見る |

```text
════════════════════════════════════════════════════════════
 停止できていません (2 件)
════════════════════════════════════════════════════════════
[FAIL] C2 (dev): port 8101 は開いていますが、待ち受けているプロセスを見つけられません
       タスク マネージャーなどで止めてから流し直してください
[FAIL] V2 HUD: port 3200 は example PID=4242 が使っています。Suite のサービスではないので止めません
       別のプログラムなら、そのプログラムを止めるか別のポートへ移してから流し直してください。コマンドラインを読めないプロセスも同じ扱いです
```

Docker Desktop が動いていないときは、コンテナも動いていないので失敗にしません（ポートが開いていれば失敗に積みます）。コンテナ `aibyss-voicevox` が動いていないのに VOICEVOX のポートが開いているときは、別の経路で動かしているものなので止めず、黄色で知らせます。

### 状態を見る — `aibyss.ps1 status`

```powershell
.\scripts\aibyss.ps1 status
```

```text
  Redis              port 6379  : 起動
  VOICEVOX           port 15021 : 起動 (0.26.0)
  irodori-TTS        port 18080 : 正常
  C2 (prod)          port 8100  : 停止
  C2 (dev)           port 8101  : 正常 (最後の読み取り 1.2 秒前) stream=aibyss:events-dev
  V2 HUD             port 3200  : 正常 stream=aibyss:events-dev (dev の設定と一致)
    OBS などからの接続 : 8 件 (同じ機械から 1 件)

Redis:
  redis_version : 7.4.12
  aibyss:events : XLEN 1234
    cg-c2-prod     lag 0 / pending 0 / consumers 1
    cg-v2          lag 0 / pending 0 / consumers 1
  aibyss:events-dev : XLEN 56
    cg-c2-dev      lag 0 / pending 0 / consumers 1
    cg-v2          lag 0 / pending 0 / consumers 1
```

- C2 と V2 は `/health` で見ます。**ポートが開いていても、consumer が止まっていれば「異常」と出ます**（`consumer_stopped`, `consumer_stale`, `append_failing`, `consumer=stale`, `redis.sub=false` など）
- `stream` はそのプロセスが読んでいるストリームです。C2 はそのモードの設定と違えば「異常」（赤）と出ます。V2 は dev と prod で同じポートを使うので、どちらの設定と一致するかを添え、どちらとも違えば黄色で出します
- V2 のアドレスとポートは dev と prod の両方の設定を試し、繋がったものを全部表示します（接続数の行もそれぞれの下に出します）。dev と prod で同じ URL なら 1 行です。アドレスだけが違う設定で全 NIC に待ち受けていると、同じプロセスが 2 行に出ることがあります。どれも繋がらなければ「停止」です
- 「異常 ※ HTTP 404」は `/health` のない古いプロセス、「異常 ※ ... stream がありません」は `stream` を返さない古いプロセスが動いているときです。`aibyss stop` で止めて起動し直してください
- 「異常 ※ ... `REDIS_STREAM_KEY` が空です」は、空の名前のストリームを読んでいるときです（`REDIS_STREAM_KEY=` と書くと既定へ戻りません）。`.env` と `.env.dev` の行を直してから起動し直してください
- 「設定が無効」は、`C2_API_PORT` や `V2_HUD_PORT` をポート番号として読めないか、`V2_HUD_HOST` に IPv6 のアドレスが書いてあるときです（接続の確認が IPv4 だけなので、`::` 以外は IPv4 で書きます）
- `lag` が増え続けているなら、その group の読み手が止まっています
- Redis へ流すのは `INFO server`, `XLEN`, `XINFO GROUPS` だけです。実発話や端末名が出るコマンドは流しません

### OBS を別の PC で動かすとき

HUD は認証がないので、既定では同じ機械からしか見えません。OBS を別の PC で動かすときは、V2 の `.env` に `V2_HUD_HOST=0.0.0.0` を書き、Firewall で 3200 の受信元を OBS の PC に絞ります。

`aibyss status` の「OBS などからの接続」が 0 件のままなら、OBS の PC は繋がっていません。次の順に確かめます。`192.0.2.10` は HUD を動かしている機械のアドレスに読み替えます（2 と 3 は OBS の PC が macOS の場合の例）。

1. **HUD の機械で接続数を見る。**

   ```powershell
   .\scripts\aibyss.ps1 status
   ```

2. **OBS の PC から HUD へ届くかを確かめる。** タイムアウトするなら、Firewall かネットワークで止まっています。

   ```bash
   curl -s --max-time 3 http://192.0.2.10:3200/health
   ```

3. **OBS の PC の送信元アドレスが、Firewall の許可先と同じかを確かめる。** Wi-Fi と有線の両方が繋がっている PC では、HUD へ向かう通信が思っていたのとは別の NIC から出ることがあります。

   ```bash
   route -n get 192.0.2.10 | grep interface   # HUD へ向かう通信が出ていく NIC（例: en0）
   ipconfig getifaddr en0                     # その NIC のアドレス。HUD の機械の Firewall ではこれを許可する
   ```

### 1 往復を確かめる — スモークテスト

```powershell
.\scripts\smoke-real-e2e.ps1              # ダミーモード（API キー不要、課金なし）
.\scripts\smoke-real-e2e.ps1 -Mode real   # real STT + LLM + TTS
```

`smoke-grounded-e2e.ps1` は今は使えません。今の L2 が `llm.final` に RAG の結果を載せず `retrieval.json` も書かないので、LLM を呼ぶ前に理由を出して `exit 1` で止まります。

C2 と V2 を起動した状態で流します。既定の向き先は dev（C2 は `http://127.0.0.1:8101`、ストリームは `aibyss:events-dev`）で、発話は本番の正史に残りません。本番へ流すときは、向き先を明示して `-AllowProd` を付けます。

```powershell
.\scripts\smoke-real-e2e.ps1 -C2Url http://127.0.0.1:8100 -StreamKey aibyss:events -AllowProd
```

V2 の接続先は、`-V2Url` を省略すると `V2_HUD_HOST` と `V2_HUD_PORT` から決めます。読み方は `start` や `status` と同じで、発行先が `aibyss:events` なら prod の設定、それ以外は dev の設定を読みます。`V2_HUD_HOST` が未指定か `0.0.0.0` なら `127.0.0.1` へ、特定のアドレスならそのアドレスへ繋ぎます。ポートをポート番号として読めないときや、`V2_HUD_HOST` が `::` 以外の IPv6 のアドレスのときは、何も流さずに `exit 1` で止まります。

発話を流す前に、C2 と V2 の `/health` の `stream` を発行先のストリームと比べます。違うか、`stream` がない（古いプロセス）ときは、待たずに理由を出して `exit 1` で止まります。

```text
[FAIL] V2: port 3200 は aibyss:events を読んでいます (期待: aibyss:events-dev)。別のモードで動いています。発話は流していません。aibyss stop で止めて、このモードで起動し直してください
```

判定は全体の件数を持ちません（補助イベントは機能の追加で増えるため）。見るのは次の 3 つです。

- `utterance.final`, `llm.final`, `tts.done` が各 1 件
- V2 が動いているなら、`links` に `tts.done` を持つ `hud.caption` が 1 件（V2 は任意です。応答がないか `/health` が `disabled` なら判定しません）
- `stream_idx` が 0 からの連番

| 終了コード | 意味 |
|---|---|
| 0 | PASS |
| 1 | FAIL（`/health` が 200 でない、C2 の `/health` が `disabled`、読んでいるストリームが違う、V2 の設定を使えない、エミッタの失敗、判定の失敗） |
| 2 | 本番への実行を拒否（`-AllowProd` なし、または C2 とストリームの食い違い） |

スモークの間だけ環境を変え、終わると元へ戻します。同じシェルで続けて `run_loop` を流しても `L2_USE_REAL_*` は残りません。実際の OBS へも接続しません（`L2_OBS_WS_URL` を空文字にします）。LangSmith は止め、継承した LLM の接続先は外します。

### Redis を再起動しても追いつくかを確かめる — `drill-redis-restart.ps1`

```powershell
.\scripts\drill-redis-restart.ps1 -DryRun   # 前提だけを確かめる（Redis には PING と XPENDING だけ）
.\scripts\drill-redis-restart.ps1           # ドリルを流す（Redis を本当に再起動する）
```

dev のストリーム（`aibyss:events-dev`）へ試験の event（`utterance.final` / `llm.final` / `tts.done` の組）を 250 ms おきに XADD し、途中で `docker compose restart redis` をします。C2 と V2 が再起動なしでつなぎ直し、取りこぼしなく追いつくかを確かめます。Docker の再起動や Redis の更新で、歴史書と HUD が黙って止まらないことの確認です。

判定は次の 4 つで、すべて成り立てば `exit 0` です。再起動の最中の XADD の失敗は数えるだけで、失敗にしません（L2 も同じく諦めて先へ進むため）。

- XADD に成功した event が、すべて C2 の `/timeline` にある（`stream_idx` は XADD の順で、0 からの連番）
- `tts.done` ごとに `hud.caption` がある（同じ `tts.done` の字幕の重複は `[WARN]` で知らせるだけ。V2 がつなぎ直した後に作り直すことがあるため）
- C2 と V2 の group（`cg-c2-dev` と `cg-v2`）の XPENDING が 0
- V2 の PID が変わらない（Redis の障害で V2 が終了していない）

あわせて、XADD の向き先の Redis の `run_id` が再起動の前後で変わったこと（本当に再起動されたこと）を確かめます。変わっていなければ、ほかが通っても FAIL です（`-RedisPort` が別の Redis を指していると、再起動しても C2 と V2 は何も経験しないため）。

前提が揃っていなければ、何も流さずに `exit 1` で止まります。C2 (dev) と V2 は、Redis の障害から自力で戻る版で起動し直しておき（`aibyss stop` の後に `aibyss-start-dev.bat`）、どちらも `/health` が 200 でこのストリームを読んでいること、2 つの group の XPENDING がドリルの前に 0 であることが要ります。L2 は止めておきます。

- **Redis を本当に再起動します。** 数秒、Redis を使うものはすべて切れます。Redis は本番と共用なので、本番の C2（`-ProdC2Url`、既定 port 8100）へ TCP で繋がるときは、何にも触れずに `exit 2` で止まります（配信中に流すと、本番の正史に穴が開くため）
- 試験の event は dev のストリームと `c2-dev.db` に残ります（`stream_id` は `drill-<日時>`、`source` は `drill`）
- 本番のストリーム（`aibyss:events`）と本番の C2（port 8100）には流しません（`exit 2`）。Redis は loopback の IP だけを指せます
- Redis へ送るのは `PING`、`INFO server`（`run_id` だけを読む）、dev のストリームへの `XADD`、`XPENDING` の要約（件数だけ）だけです。ストリームの中身（実発話）は読みません
- 失敗や中断（Ctrl+C）で抜けたときは、Redis が応答するかを確かめ、止まっていれば `docker compose up -d redis` で戻すよう表示します（自分では戻しません）

| 終了コード | 意味 |
|---|---|
| 0 | PASS |
| 1 | FAIL（前提が揃っていない、再起動に失敗した、再起動されていない、判定の失敗） |
| 2 | 本番への実行を拒否（本番のストリームや本番の C2 を指している、本番の C2 が動いている） |

### 全リポのテスト — `check-all.ps1`

```powershell
.\scripts\check-all.ps1            # L2, C2, V2, WS を全部流す
.\scripts\check-all.ps1 -Only ws   # 絞る（l2, c2, v2, ws をカンマ区切り）
```

| リポ | 流すもの |
|---|---|
| L2, C2 | `uv run --frozen --all-extras pytest`, `uv lock --check` |
| V2 | `node -v`（`engines` を満たさなければ失敗）, `pnpm typecheck`, `pnpm test` |
| WS | `scripts/tests/run-all.ps1` |

無料で、外部のサービスに触りません。環境の変更（`PYTHON_DOTENV_DISABLED=1`、`DOTENV_CONFIG_PATH` は存在しないファイル、`REDIS_URL` は閉じたポート、`REDIS_STREAM_KEY` は外す、など）は子プロセスにだけ渡すので、流したシェルは変わりません。流したシェルに残っている `PYTEST_ADDOPTS`, `PYTEST_PLUGINS`, `NODE_OPTIONS` と、`C2_`, `V2_`, `L2_` で始まる変数も子へ渡さないので、結果はシェルの状態で変わりません。実行中は Ctrl+C で止められ、そのとき流していたコマンドも止めます。

判定は junit と json の結果ファイルで行い、失敗の集合を [`scripts/known-failures.json`](scripts/known-failures.json) と比べます。

| 状況 | 結果 |
|---|---|
| 失敗が既知のものだけ | `exit 0` |
| 既知にない失敗がある（`[NEW]`） | `exit 1` |
| 既知なのに失敗しなかった（`[RESOLVED]`） | `exit 1`。直っているので一覧から消してください |
| 流せなかった（ツールがない、結果ファイルがない、時間切れ） | `exit 1` |
| 1 件も流れなかった（テストがない、全件 skip。ID は `<リポ>::<ツール>::no-tests`） | `exit 1` |
| `-Only` に流すリポがない（空文字やカンマだけ） | 何も流さずに `exit 1` |

各ステップの件数は次の形で出ます。skip の数は `report.json` の `steps` にも `skipped` として残ります。全件 skip でない限り、skip の数では失敗にしません。

```text
      -> 142 件中 (skip 2 件) 失敗 0 件
```

既知の失敗の ID は、`reports/check-all/report.json` の `failures` からそのまま写せます。各コマンドの出力も同じ場所に `<リポ>-<ツール>.log` として残ります（`reports/` は git の対象外です）。

### スクリプト自身のテスト

```powershell
pwsh -File .\scripts\tests\run-all.ps1
```

判定の部品は `scripts/lib/` にあり、`scripts/tests/` のテストから流します。pwsh だけで動きます（Pester は不要）。動いている実サービスには触りません。ポートは OS に空きを選ばせた高位ポート、C2 や V2 は loopback の偽の HTTP サーバ（`System.Net.HttpListener`）、LAN 側のアドレスは `127.0.0.2`、`docker` や `uv` は `PATH` の先頭に置いた偽物（`scripts/tests/fake-tools/`）です。子のスクリプトは `scripts/tests/pwsh-utf8.cmd` から起動して console を UTF-8 にするので、日本語を表せないコードページの Windows でも、出力の比較は同じ結果になります。

`stop-services.ps1` のテストは、高位ポートで listen する使い捨てのプロセスを本当に止めます。流すのは既定のポートと、窓とプロセスのパターンを書き換えた写しで、それらの差し替えが足りなければ何もせずに `exit 2` で終わるので、実サービスと実の窓へは届きません。流す前に、差し替えのパターンが使い捨てにしか一致しないことを確かめ、最後に、実物の形のプロセスが消えていないことを確かめます（流している間にサービスを止めると、この確認が赤くなります）。

### トラブルシュート

| 症状 | 確かめること |
|---|---|
| `[FAIL] Docker` | Docker Desktop を起動してから流し直す |
| `[FAIL] C2` / `[FAIL] V2` で `HTTP 404` | `/health` のない古いプロセスが動いている。`aibyss stop` で止めてから流し直す。別のプログラムがそのポートを使っていることもあり、そのときは `aibyss stop` が止めずに赤く出す |
| `[FAIL] V2` で「別のモードで動いています」 | 別のモードのプロセスが同じポートで動いている。`aibyss stop` で止めてから流し直す |
| `[FAIL] C2` / `[FAIL] V2` で「古いプロセスが動いています」 | `/health` に `stream` を返さない古いプロセスが動いている。`aibyss stop` で止めてから流し直す |
| `[FAIL] V2` で「IPv4 のアドレスを書いてください」 | `V2_HUD_HOST` に `::` 以外の IPv6 のアドレスが書いてある。接続の確認が IPv4 だけなので、IPv4 のアドレスへ直す |
| 「ポート番号として読めません」 | `.env` か `.env.dev` の `C2_API_PORT`, `V2_HUD_PORT` を 1 から 65535 の整数へ直す |
| `aibyss stop` で「待ち受けているプロセスを見つけられません」 | ポートは開いているのに持ち主が分からない。タスク マネージャーなどで止めてから流し直す |
| `aibyss stop` で「Suite のサービスではないので止めません」 | そのポートを別のプログラムが使っている。名前と PID を見て、そのプログラムを止めるか、Suite のポートを変える（`C2_API_PORT`, `V2_HUD_PORT`）。Suite のサービスなのに出るときは、管理者の窓で動かしていてコマンドラインを読めない。その窓で止める |
| `aibyss stop` で `[FAIL] 設定の外のサービス` | 設定を書き換える前に起動したサービスなどが残っていて止められないか、プロセスの一覧（`Win32_Process`）を読めない。タスク マネージャーなどで確かめて止めてから流し直す |
| `[FAIL] C2` / `[FAIL] V2` で `.env.dev` がない | そのリポジトリで `cp .env.dev.example .env.dev` |
| V2 の窓に `.env を本番設定に修正してください` | 本番で読む V2 の `.env` の `REDIS_STREAM_KEY` が `aibyss:events-dev` になっている。`aibyss:events` に直し、開発の値は `.env.dev` に書く |
| `[FAIL] C2` / `[FAIL] V2` で「`REDIS_STREAM_KEY` が未設定です」「空です」「本番の `aibyss:events` です」「dev の `aibyss:events-dev` です」 | そのモードの run スクリプトも起動しない値が設定に書いてある。添えられた案内のとおりに dev は `.env.dev`、prod は `.env` を直す |
| `/health` が `disabled` | そのサービスの `.env` の `REDIS_URL` が空で、イベントを受け取っていない |
| `[FAIL] VOICEVOX` で版が違う | `docker rm -f aibyss-voicevox` で古いコンテナを消してから流し直す |
| `excludedportrange` の行が添えられている | そのポートは Windows が予約していて bind できない。別のポートへ変えるか（`C2_API_PORT`, `V2_HUD_PORT` を `.env` か `.env.dev` に書く。L2 の `L2_C2_URL`, `L2_V2_URL` も合わせる）、予約を解放する |
| `[FAIL] Redis` で LAN 側から繋がる | `docker-compose.yml` の `ports` が `127.0.0.1:` で始まっているかを見る |
| スモークが exit 2 | 本番を指している。意図どおりなら `-AllowProd` を付ける |
| スモークが「別のモードで動いています」で止まる | C2 か V2 が発行先と違うストリームを読んでいる。`aibyss stop` で止めて、そのモードで起動し直す |
| スモークが「古いプロセスが動いています」で止まる | `/health` に `stream` を返さない古いプロセスが動いている。`aibyss stop` で止めて起動し直す |
| スモークが「V2 は動いていません」と言うのに V2 は動いている | `-V2Url` か、`V2_HUD_HOST`, `V2_HUD_PORT` を確かめる。表示の URL に V2 がいない |
| `check-all` の `no-tests` | 1 件も流れていない。全件 skip になっていないかを `reports/check-all/<リポ>-<ツール>.log` で見る |

---

## ローカル実行の流れ

> Step 1 と Step 6 の例は、開発の向き先（`aibyss:events-dev`、C2 は 8101 と `c2-dev.db`）を使います。本番の正史（追記のみで、戻しにくい記録）には残りません。1 往復の確認だけなら `scripts/smoke-real-e2e.ps1` が手早いです（既定はダミーの応答で、LLM の料金はかかりません）。

Walking Skeleton の実装状況に合わせて段階的に整備しています。  
各 Step の詳細と決定事項は [`docs/plan/walking-skeleton.md`](docs/plan/walking-skeleton.md) を参照してください。

### Step 1 — インフラ起動（Redis Streams のみ）

> **いま動くもの**: Redis / C2 / V2 / L2 を、どれも手元の PC で起動できます。L2 は、複数のキャラクターが声の呼びかけに答え、
> 記憶（C2 の記録の意味検索）と Web を自分で調べ、手を挙げて話に加わります。V2 は、字幕・吹き出し・キャラクターの状態を
> OBS のブラウザソースへ WebSocket で送ります。

#### 前提

- [Docker Desktop](https://www.docker.com/products/docker-desktop/) がインストール済みであること
- 全リポジトリを同じ親ディレクトリに clone 済みであること

L2（`aibyss-lab-lounge`）だけは `develop` を取ります。Suite で組み合わせる L2 は `develop` で、`main` は単体で公開している前の版です。

```bash
git clone -b develop https://github.com/think-ai-lab/aibyss-lab-lounge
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

Redis の版は `docker-compose.yml` で 7.4.12 に固定しています。Redis 7.4 のライセンスは RSALv2 / SSPLv1 で、OSI の認めるオープンソースではありません。手元で動かす分には制限にあたりませんが、組みこんで配るときは条件を確かめてください。

#### 3. Redis の疎通を確認する

```bash
# PONG が返れば成功
docker compose exec redis redis-cli ping

# 開発のストリームに手動でテストメッセージを送る（任意）
docker compose exec redis redis-cli XADD aibyss:events-dev '*' test ping
# 読み取り確認
docker compose exec redis redis-cli XRANGE aibyss:events-dev - +
```

#### 4. 停止・データ削除

```bash
# コンテナ停止（データは redis_data volume に保持される）
docker compose down

# データごと削除する場合（redis_data の全データ（本番のストリームと group を含む）が消える点に注意）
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

受け入れ条件 A〜G をすべて手元で通す手順。開発の設定（ストリーム `aibyss:events-dev`、C2 はポート 8101）で流すので、本番の記録には残りません。

> **前提**:
> - C2 と V2 のリポジトリで、`.env.example` を `.env` に、`.env.dev.example` を `.env.dev` にコピー済み
> - L2 は `.env.example` を `.env` にコピーし、`uv sync --frozen --all-extras` を済ませている
> - V2 は、`pnpm install` を済ませている
> - L2 の `L2_USE_REAL_LLM` などが `false`（雛形の値）なら、ダミー応答になり、LLM の料金はかかりません（C2 に Voyage AI の鍵を書いていると、文の埋め込みの分だけかかります）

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
.\scripts\run_dev.ps1
```

成功ログ: `Consumer Group 作成: stream=aibyss:events-dev group=cg-c2-dev`（2 回目からは `Consumer Group 既存のためスキップ: ...`）

#### 3. V2 を起動する（別ターミナル）

```powershell
cd aibyss-nautilus-v2
.\scripts\run_dev.ps1
```

成功ログ: `[v2] HUD サーバ起動: http://127.0.0.1:3200`  
成功ログ: `[v2] Redis 接続完了: redis://127.0.0.1:6379`

ブラウザで `http://127.0.0.1:3200` を開いておく（字幕エリアが白枠で表示されれば待機中）。

#### 4. L2 エミッタを実行する（別ターミナル）

エミッタは L2 の `.env`（本番の値）を読むので、この窓の環境変数で開発の向き先にします（`.env` より優先されます）。

```powershell
cd aibyss-lab-lounge
$env:REDIS_STREAM_KEY = "aibyss:events-dev"
$env:L2_C2_URL = "http://127.0.0.1:8101"
uv run python -m lab_lounge.emitter "今日の天気を教えて"
```

出力の `stream_id` をコピーしておく（次の確認で使用）。

#### 5. 受け入れ条件を確認する

```powershell
# stream_id を変数に代入（エミッタ出力からコピー）
$sid = "ここに stream_id を貼り付け"

# A/B/C/D: タイムラインを確認
Invoke-RestMethod "http://127.0.0.1:8101/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5

# E: V2 HUD 字幕表示 → ブラウザで確認済みであればOK

# F: 重複排除（期待: 1回目 201、2回目 409）
$body = '{"ver":"0.1","event_id":"fffffff0-0000-4000-8000-000000000001","ts":"2026-01-01T00:00:00.000Z","stream_id":"dup-test","session_id":"s1","trace_id":"00000000000000000000000000000001","type":"utterance.final","source":"lab-lounge","payload":{"text":"dup"}}'
Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:8101/events" -ContentType "application/json" -Body $body
# -> inserted: True  (201)
Invoke-RestMethod -Method Post -Uri "http://127.0.0.1:8101/events" -ContentType "application/json" -Body $body
# -> 409 エラーが出れば OK（前に流したことがあれば、1 回目も 409）

# G: 再起動耐性（C2 を Ctrl+C → 再起動後に timeline が残ることを確認）
# C2 再起動後に再度:
Invoke-RestMethod "http://127.0.0.1:8101/timeline?stream_id=$sid" | ConvertTo-Json -Depth 5
```

#### 成功判定

件数は、吹き出し（`bubble.update`）とその字幕の分だけ多くなるので、全体の数は見ません。

| # | コマンド | 期待される結果 |
|---|---------|-------------|
| A | `GET /timeline?stream_id=$sid` | `utterance.final` / `llm.final` / `tts.done` が各 1 件。`links` に `tts.done` を持つ `hud.caption` が 1 件 |
| B | 同上 | `stream_idx` が 0 からの連番（欠番なし） |
| C | 同上 | source: `hud.caption` は nautilus-v2、ほかは lab-lounge |
| D | 同上 | `ver: "0.1"`、`event_id` が UUID 形式、全必須フィールドあり |
| E | ブラウザ `http://127.0.0.1:3200` | 字幕エリアに LLM ダミー応答テキストが表示される |
| F | 同一 `event_id` を 2 回 POST | 1 回目 `201`、2 回目 `409` |
| G | C2 再起動後に `GET /timeline` | データが保持されている |

#### どのログを見れば成功か

| サービス | 成功ログ |
|---------|---------|
| L2 | `published: type=... event_id=...` が `utterance.final` / `llm.final` / `tts.done` の 3 行出る |
| C2 | `appended: event_id=<uuid> type=<type> stream_id=<sid> stream_idx=<n>` がイベントごとに出る |
| V2 | ブラウザのイベントログ欄に `hud.caption` が追記される（字幕を作ったことのログは出ない） |
| Redis | `docker compose exec redis redis-cli XLEN aibyss:events-dev` が増えている |

### テスト方針（暫定）

| フェーズ | 内容 | コマンド例 |
|----------|------|-----------|
| ユニット | 関数・クラス単体 | `pnpm test` / `uv run pytest` |
| 統合 | サービス内 DB / キャッシュ結合 | `check-all.ps1`（テスト専用の Redis を立てて流す） |
| E2E | サービス間イベントフロー全通し | `pnpm test:e2e`（予定。まだ無い） |
| スキーマ検証 | Event Envelope の JSON 検証 | `ajv validate -s specs/event-envelope-0.1.schema.json -d specs/examples/*.json` |

CI は **GitHub Actions** です。C2・V2・L2 は、`main`（L2 は `develop`）と `ci/` で始まる枝への push と pull request で、GitHub の Windows のテストが流れます（各リポの `.github/workflows/ci.yml`）。WS のテストと、Redis の統合テストは GitHub では流れないので、手元の [`check-all.ps1`](#全リポのテスト--check-allps1) で流します。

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