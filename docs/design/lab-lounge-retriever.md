# Lab Lounge Retriever 設計

> v0.1 (2026-04-11) — Sprint Axis B Block 4 で新設。L2 の RAG コンポーネント抽象化と C2 連携方針。

---

## 1. 責務の要約

**Lab Lounge Retriever は「意味検索の窓口」**。LLM に渡す文脈情報を複数のデータソースから収集し、LangGraph の検索ノードに一元的に提供する。L2 自体は embedding モデルや vector DB を持たず、**Retriever 抽象を通じて複数のデータソースを透過的に切り替え・統合**する。

**やらないこと**:
- embedding モデル管理 → LocalRetriever は OpenAI API、C2Retriever は C2 の内部事情
- vector index 管理 → LocalRetriever は `data/index/` ファイル、C2Retriever は C2 の DB
- 検索アルゴリズム実装 → それぞれのバックエンドに委譲

---

## 2. 2 つのデータソース

L2 が参照する知識は性質が異なる 2 種類に分かれる:

| 名称 | 内容 | 性質 | 更新頻度 | 実装 |
|------|------|------|---------|------|
| **固定知識** | seed corpus (`docs/kb/*.md` など) — サービス設計書・ラボ紹介・人物紹介 | **静的** | ビルド時 (`build_index.py`) | `LocalRetriever` |
| **会話履歴** | 過去の発話・応答 (`utterance.final` + `llm.final` events) | **動的** | ストリーミング更新 | `C2Retriever` (HTTP) |

固定知識は「このキャラが何者か、このラボが何をしているか」といった**世界観情報**。会話履歴は「さっき何を話した、先週このテーマを話した」といった**時系列記憶**。両者を組み合わせることで「固有の世界観を持ちつつ過去を覚えているキャラクター」が実現する。

---

## 3. クラス階層

```mermaid
flowchart TD
    Base["Retriever (ABC)<br/>retrieve(query: str, top_k: int) -> list[RetrievedDoc]"]
    Local["LocalRetriever ← 既存 (Grounded E2E v1)<br/>・OpenAI text-embedding-3-small + numpy コサイン類似度<br/>対象: {kb_path}/chunks.json + embeddings.npy"]
    C2["C2Retriever ← 新設 (Block 4)<br/>・httpx で C2 の GET /retrieve を呼ぶ HTTP クライアント<br/>対象: C2 の raw_events (utterance.final + llm.final)<br/>L2 は embedding モデル・vector DB の知識を一切持たない<br/>Block 5 で exclude_event_ids パラメータ追加 (自己参照防止)"]
    Recent["RecentC2Retriever ← 新設 (Block 5 / Phase 1.5)<br/>・httpx で C2 の GET /retrieve/recent を呼ぶ時系列クライアント<br/>コンストラクタで stream_id を受け取り、query は無視<br/>対象: C2 の raw_events から直近 N 件 (stream_id 単位)<br/>LIKE 検索の時系列リコール限界 (TD-1) を補完"]
    Composite["CompositeRetriever ← 新設 (Block 4)<br/>・複数の Retriever を束ね、結果をスコア正規化してマージ"]

    Base --> Local
    Base --> C2
    Base --> Recent
    Base --> Composite
```

### 3.1 `Retriever` 抽象クラス (既存、変更なし)

`src/lab_lounge/retriever.py` に既に存在する。Block 4 ではそのまま継承する:

```python
class Retriever(ABC):
    @abstractmethod
    def retrieve(self, query: str, top_k: int = 3) -> list[RetrievedDoc]:
        """query に関連するドキュメントを top_k 件返す。"""
```

戻り値 `RetrievedDoc` も既存:
```python
@dataclass
class RetrievedDoc:
    doc_id: str
    text: str
    score: float   # 0.0–1.0 (コサイン類似度または正規化後)
    source: str    # "kb:foo.md" or "c2:utterance.final" など
```

### 3.2 `LocalRetriever` (既存、変更なし)

Grounded E2E v1 で導入済み。`{kb_path}/chunks.json` と `{kb_path}/embeddings.npy` を読み込んで、OpenAI `text-embedding-3-small` でクエリを embed してコサイン類似度で検索する。詳細は `retriever.py:73-160`。

### 3.3 `C2Retriever` (新設)

**設計原則**: **L2 は C2 の内部実装を知らない純粋な HTTP クライアント**。

- L2 は `GET /retrieve?q=...&k=...&stream_id=...` を呼ぶだけ
- 応答を `RetrievedDoc` のリストに変換して返す
- C2 が内部で LIKE → sqlite-vec → 将来の pgvector へ切り替えても、L2 の実装は**1 行も変わらない**
- C2 側のモデル差し替え・再インデックス・バックエンド変更が L2 の運用に影響しない

**設計原則の検証**: Sprint Axis C (2026-04-11) で C2 の `/retrieve` が LIKE 検索 → sqlite-vec + voyage-4-large の意味検索に置き換わったが、`C2Retriever` / `RecentC2Retriever` / `CompositeRetriever` は 1 行も変更していない。HTTP 契約 (`q`, `k`, `stream_id`, `exclude_event_ids`) が不変であれば L2 は C2 の内部バックエンド変更を感知しない。レスポンスに追加された `search_mode` フィールドは新規追加なので既存パースを壊さない。

**インターフェイス (Python)**:
```python
class C2Retriever(Retriever):
    def __init__(
        self,
        base_url: str,                # 例: "http://localhost:8100"
        top_k: int = 3,
        timeout_s: float = 0.6,        # budget_ms / 1000
    ): ...

    def retrieve(self, query: str, top_k: int = 3) -> list[RetrievedDoc]:
        """
        C2 の GET /retrieve を同期呼び出し。
        httpx.HTTPError / TimeoutException / その他例外 → warning ログ + 空リスト (fail-open)
        """
```

**フォールバック戦略**:
- C2 到達不能 (接続エラー / DNS 失敗 / HTTP 5xx) → warning ログ + 空リスト
- タイムアウト (budget_ms 超過) → warning ログ + 空リスト
- レスポンス JSON パース失敗 → error ログ + 空リスト
- **いかなる場合も L2 の応答パイプラインを止めない**

**HTTP リクエスト形式**:
```
GET /retrieve?q=<query>&k=<top_k>
```

**レスポンス → RetrievedDoc 変換**:
```python
{
  "results": [
    {
      "event_id": "uuid...",
      "type": "utterance.final",
      "ts": "2026-04-11T01:38:02.130Z",
      "stream_id": "...",
      "score": 1.0,
      "excerpt": "ミミ様、今日の天気は？"
    },
    ...
  ],
  "timed_out": false,
  "elapsed_ms": 12
}
```
↓
```python
[
    RetrievedDoc(
        doc_id="uuid...",
        text="ミミ様、今日の天気は？",
        score=1.0,
        source="c2:utterance.final",
    ),
    ...
]
```

**Block 5 追加仕様 (exclude_event_ids)**:

Block 5 で `C2Retriever` に `exclude_event_ids` パラメータを追加。呼び出し時点の utterance.final.event_id を渡すことで、**ナルシシスティック RAG (自己参照)** を防止する。

```python
C2Retriever(
    base_url="http://localhost:8100",
    exclude_event_ids=["uuid-current-turn"],  # 現ターンの utterance_id
)
```

C2 の `/retrieve` エンドポイントが `NOT IN (:exclude_ids)` で SQL 側フィルタするため、L2 側で後処理する必要はない。

### 3.4 `RecentC2Retriever` (新設 / Block 5 / TD-1 対応)

**動機**: `C2Retriever` の LIKE 検索では「さっきの話は?」のような時系列リコール要求に対応できない。query と過去発話の文字列一致がないため、ヒットしない。Phase 5 実機検証で明示化された課題 (Block 4 TD-1)。

**解決策**: query を無視し、stream_id 単位で直近 N 件を返す専用 Retriever。C2 側の新エンドポイント `GET /retrieve/recent` を叩く。

**インターフェイス**:
```python
class RecentC2Retriever(Retriever):
    def __init__(
        self,
        base_url: str,
        stream_id: str,                       # 必須、セッション固有
        top_k: int = 5,
        timeout_s: float = 0.6,
        exclude_event_ids: list[str] | None = None,
    ): ...

    def retrieve(self, query: str, top_k: int = 3) -> list[RetrievedDoc]:
        """query は無視される。stream_id の直近 max(top_k, default_top_k) 件を返す。"""
```

**設計原則**:
- **query 無視**: 時系列ベースのため、発話内容との一致に依存しない。`retrieve()` の `query` 引数は ABC 互換のため受け取るだけで使わない
- **stream_id 必須**: コンストラクタで渡す。呼び出し側 (_build_retriever_from_env) が毎ターン新規構築する
- **primary C2 のみ**: readonly C2 (prod) に対する dev stream_id の recent は 0 件返すだけで無駄なので、`L2_C2_URL_READONLY` には接続しない
- **fail-open**: 接続エラー / タイムアウト → 空リスト + warning ログ、L2 の応答を止めない
- **source 識別**: 結果の `source` は `"c2-recent:utterance.final"` 形式 (LIKE 由来の `"c2:*"` と区別)

**HTTP リクエスト**:
```
GET /retrieve/recent?stream_id=<X>&k=<N>[&exclude_event_ids=<csv>]
```

**`C2Retriever` と `RecentC2Retriever` の使い分け**:

| クラス | クエリの使い方 | 得意分野 | 例 |
|--------|-------------|---------|----|
| `C2Retriever` | LIKE 検索に使う | 固有名詞・キーワードの明示マッチ | 「ミミ様のプロフィール」 |
| `RecentC2Retriever` | 無視 | 時系列リコール (文字列一致不要) | 「さっきの話」「前のターン」 |

両方とも同じ CompositeRetriever に組み込んで並行呼び出しする。

### 3.5 `CompositeRetriever` (新設)

複数の Retriever を束ねて並行呼び出しし、結果を統合する。Dual-source RAG の中核。

**コンストラクタ**:
```python
retrievers = [
    LocalRetriever(kb_path="data/index"),
    C2Retriever(base_url="http://localhost:8100"),
]
composite = CompositeRetriever(retrievers)
```

**`retrieve()` の動作**:
1. 各 Retriever を順番に呼び出す (将来は asyncio.gather で並行化)
2. それぞれの結果に対して**スコア正規化**を実施 (次節参照)
3. 全結果を結合してスコア降順でソート
4. 上位 `top_k` 件を返す

**エラー処理**:
- 1 つの Retriever が例外を投げても他方は生き続ける
- 例外は warning ログに記録し、その Retriever の結果を空リストとして扱う

#### 3.4.1 スコア正規化

LocalRetriever と C2Retriever は異なる embedding モデルで類似度を計算している (v0.2 以降):
- LocalRetriever: OpenAI `text-embedding-3-small` (1536 次元、L2 類似度)
- C2Retriever: Voyage `voyage-4-large` (1024 次元、コサイン類似度)

これらのスコアを直接比較すると、モデルの分布の違いで一方が常に優位になってしまう。対策として**各 Retriever の結果集合内で min-max 正規化**する:

```python
def _normalize_scores(docs: list[RetrievedDoc]) -> list[RetrievedDoc]:
    if not docs:
        return []
    scores = [d.score for d in docs]
    lo, hi = min(scores), max(scores)
    if hi == lo:
        return [replace(d, score=1.0) for d in docs]  # 全て同率 → 1.0
    return [
        replace(d, score=(d.score - lo) / (hi - lo))
        for d in docs
    ]
```

これにより、各 Retriever の top-1 は常に 1.0、worst は 0.0 となり、公平に merge できる。

**Phase 1 (v0.1, LIKE 検索)** の時点では C2Retriever は常に score=1.0 を返すため正規化は無害。Phase 2 (sqlite-vec + voyage-4-large) に入ったときにはじめて意味を持つ。

#### 3.4.2 L2 LocalRetriever の voyage-4-large 統一について

**Block 4 の範囲外**。現在 L2 LocalRetriever は text-embedding-3-small を使っている。将来的に voyage-4-large に揃えるか否かは独立タスクで判断する。それまではスコア正規化で吸収する。

統一のメリット:
- 単一モデルでコスト予算を集中管理できる
- スコアの意味が一貫するため正規化が不要になる
- Voyage API の 200M tokens/月無料枠を最大活用できる

統一のデメリット:
- 既存の seed corpus index を作り直す必要がある (`build_index.py` の書き換え + 既存 `embeddings.npy` の破棄)
- LocalRetriever のテスト (既存 22 件) のモック更新

---

## 4. LangGraph ノードとの統合

### 4.1 `_retrieval_node` の分岐ロジック

`src/lab_lounge/graph.py` の `_retrieval_node` (line 382-439) は、`L2_USE_C2_RETRIEVER` 環境変数に応じて Retriever を選択する:

```python
import os
from .retriever import LocalRetriever, C2Retriever, CompositeRetriever

def _retrieval_node(state: PipelineGraphState) -> dict:
    if not state["enable_rag"]:
        return {...}  # RAG 無効時は早期 return (既存動作)

    if os.environ.get("L2_USE_C2_RETRIEVER", "false").lower() == "true":
        c2_url = os.environ.get("L2_C2_URL", "http://localhost:8100")
        c2_top_k = int(os.environ.get("L2_C2_RETRIEVER_TOP_K", "3"))
        c2_budget_s = float(os.environ.get("L2_C2_RETRIEVER_BUDGET_MS", "600")) / 1000
        retriever = CompositeRetriever([
            LocalRetriever(state["kb_path"]),
            C2Retriever(c2_url, top_k=c2_top_k, timeout_s=c2_budget_s),
        ])
    else:
        retriever = LocalRetriever(state["kb_path"])

    docs = retriever.retrieve(state["text"], top_k=state["rag_top_k"])
    # ... 既存処理 (rag_context 生成など)
```

### 4.2 legacy パス (`pipeline.py`) の同等変更

`_run_pipeline_legacy` (line 322 付近) も同じ分岐を追加する。LangGraph 不在環境での互換性維持。

---

## 5. 設定 (環境変数)

### 5.1 既存 (変更なし)
- `L2_ENABLE_RAG` (default `false`) — RAG 機能のマスタースイッチ
- `L2_KB_PATH` (default `./data/index`) — LocalRetriever の index ディレクトリ
- `L2_RAG_TOP_K` (default `3`) — 最終的に LLM に渡す件数

### 5.2 新設 (Block 4)
- `L2_USE_C2_RETRIEVER` (default `false`) — C2Retriever を Composite に組み込むか
- `L2_C2_URL` (default `http://localhost:8100`) — **主** C2 のベース URL (このプロファイルで書き込まれたデータが最終的に保存される C2)
- `L2_C2_URL_READONLY` (default 空) — **副** C2 のベース URL (任意、read-only で追加参照する 2 つ目の C2)
- `L2_C2_RETRIEVER_BUDGET_MS` (default `600`) — 1 回の /retrieve 呼び出しのタイムアウト ms
- `L2_C2_RETRIEVER_TOP_K` (default `3`) — C2Retriever 単独の取得件数 (CompositeRetriever 側でさらに merge して top_k に絞る)

### 5.2.1 新設 (Block 5 / Phase 1.5)
- `L2_USE_C2_RECENT` (default `true`) — RecentC2Retriever を Composite に組み込むか (L2_USE_C2_RETRIEVER が true のときのみ有効)
- `L2_C2_RECENT_TOP_K` (default `5`) — RecentC2Retriever 単独の取得件数
- `L2_C2_RECENT_SCOPE` (default `global`) — 検索範囲
    - `global`: 全ストリーム横断で直近 N 件を取得 (**default**、セッションまたぎメモリ)
    - `session`: 現ターンの stream_id に限定 (セッション内メモリのみ、過去セッションは見えない)
    - 不正値は warning 出して global にフォールバック

### 5.3 フォールバック動作表

| `L2_ENABLE_RAG` | `L2_USE_C2_RETRIEVER` | `L2_C2_URL_READONLY` | C2 稼働状態 | 動作 |
|-----------------|----------------------|----------------------|-----------|------|
| false | (任意) | (任意) | (任意) | RAG 完全スキップ (既存動作) |
| true | false | (任意) | (任意) | LocalRetriever のみ (既存動作) |
| true | true | 未設定 | 主 ○ | CompositeRetriever = Local + C2(主) |
| true | true | 未設定 | 主 ✗ | **LocalRetriever 結果のみ継続** (C2 fail-open) |
| true | true | 設定済 | 主○ 副○ | CompositeRetriever = Local + C2(主) + C2(副) |
| true | true | 設定済 | 主○ 副✗ | Local + C2(主) のみ (副 fail-open) |
| true | true | 設定済 | 主✗ 副○ | Local + C2(副) のみ (主 fail-open) |

### 5.4 プロファイル分離 (prod / dev)

本番データを汚染せずに開発 / 手動テストを行うため、3 プロファイル構成を採用:

| プロファイル | `REDIS_STREAM_KEY` | `L2_C2_URL` | `L2_C2_URL_READONLY` | 書き込み先 DB | 読み取り元 |
|-------------|--------------------|-------------|----------------------|--------------|----------|
| **prod** | `aibyss:events` | `http://localhost:8100` (prod C2) | (未設定) | `c2.db` | `c2.db` のみ |
| **dev** | `aibyss:events-dev` | `http://localhost:8101` (dev C2) | `http://localhost:8100` (prod C2) | `c2-dev.db` | `c2-dev.db` + `c2.db` (両方) |
| **test** | (モック) | (モック) | (モック) | (in-memory) | (モック) |

**非対称性**:
- dev プロファイルは **書き込み先 = dev C2 のみ** (aibyss:events-dev ストリーム経由で c2-dev.db へ)
- dev プロファイルは **読み取り元 = dev + prod 両方** (CompositeRetriever で結合)
- これにより: **prod → dev 読み取りは可能**、**dev → prod 書き込みは不可能**

**配置**: 2 つの C2 インスタンスを同時起動する:
- Terminal 1: `aibyss-coral-chronicle/scripts/run_prod.ps1` (port 8100, c2.db, aibyss:events)
- Terminal 2: `aibyss-coral-chronicle/scripts/run_dev.ps1` (port 8101, c2-dev.db, aibyss:events-dev)
- Terminal 3: `aibyss-lab-lounge/scripts/run_dev.ps1` (L2 dev mode, L2_C2_URL=8101, L2_C2_URL_READONLY=8100)

L2 本番運用時は通常の `.env` を使い `L2_C2_URL_READONLY` を設定しないことで、開発データの混入を防ぐ。

---

## 6. 段階的導入計画

| Phase | Sprint | C2 側 | L2 側 | 状態 |
|-------|--------|------|------|------|
| **Phase 1** | Axis B Block 4 | GET /retrieve (LIKE 検索) | C2Retriever + CompositeRetriever 新設 | ✅ 完了 |
| **Phase 1.5** | Axis B Block 5 | GET /retrieve/recent + /retrieve に exclude_event_ids 追加 | RecentC2Retriever + _run_agent の TD-2 指示ラッパー | ✅ 完了 |
| **Phase 2** | Axis C (2026-04-11) | sqlite-vec + voyage-4-large + Embedding Deriver + reindex.py + LIKE fallback | **無変更** (HTTP 経由のまま、L2 は 1 行も触らず) | ✅ 完了 |
| Phase 3 | 将来 | + NOTE 自動生成、topic clustering | ルーターが NOTE を引くバージョンに拡張? (TBD) | 未着手 |
| Phase 4 | 将来 | + conversation deduplication (同一発話を過去から引く鸚鵡返し回避) | 重複除去ロジックを CompositeRetriever に追加 | 未着手 |

### Phase 2 移行時の影響範囲 (実測値)

**C2 側**: sqlite-vec 仮想テーブル追加、Embedding Deriver 追加、`embeddings` テーブル追加、Voyage API httpx クライアント追加、`/retrieve` の semantic 経路 + LIKE fallback 差し替え、`scripts/reindex.py` CLI 追加、pyproject.toml に `sqlite-vec>=0.1.6` / `numpy>=1.26` 追加。テスト +29 件 (計 106 件)。

**L2 側**: **無変更** — `C2Retriever` / `RecentC2Retriever` / `CompositeRetriever` のコードは 1 行も変わらず、L2 テストも全通過したまま。HTTP 契約が不変であれば C2 の内部バックエンド変更は L2 に伝播しない。

これが「L2 を再デプロイせずに C2 だけで RAG を進化させられる」設計の肝であることが実証された。

---

## 7. テスト戦略

### 7.1 ユニットテスト (`tests/test_retriever.py` 追加分)

**`TestC2Retriever`** (+5 件):
- `test_returns_empty_on_connection_error` — httpx 接続失敗 → `[]` + warning ログ
- `test_returns_empty_on_timeout` — タイムアウト → `[]` + warning
- `test_parses_c2_response` — モックレスポンスを `RetrievedDoc` にマッピング
- `test_passes_top_k_param` — `top_k` が HTTP query に渡される
- `test_source_prefix` — `source="c2:utterance.final"` 形式になる

**`TestCompositeRetriever`** (+4 件):
- `test_merges_results_from_multiple_retrievers` — 2 retriever の結果を統合
- `test_sorts_by_score_descending` — 正規化後スコア順
- `test_caps_at_top_k` — 指定件数を超えない
- `test_one_retriever_failing_does_not_break_all` — 1 つ失敗しても他が返る

### 7.2 パイプライン統合テスト (`tests/test_rag_pipeline.py` 追加分)

**`TestRAGPipelineWithC2Retriever`** (+3 件):
- `test_l2_use_c2_retriever_enabled_uses_composite` — env true で CompositeRetriever が使われる
- `test_l2_use_c2_retriever_disabled_uses_local_only` — env false (default) で LocalRetriever のみ
- `test_c2_unreachable_falls_back_to_local` — C2 HTTP 失敗時、LocalRetriever 結果だけで応答生成される

### 7.3 実機 E2E 確認 (手動)

1. Redis + C2 + L2 を起動し、`L2_USE_C2_RETRIEVER=true` で run_loop 開始
2. 1 ターン目: 新しい話題で発話 → C2 がまだ空なので LocalRetriever のみヒット → 通常応答
3. 2 ターン目: 「さっきの話は?」と聞く → C2Retriever が 1 ターン目の utterance.final + llm.final を拾う → 文脈継続応答
4. C2 を停止 → 3 ターン目: 応答は継続するが warning ログ `C2Retriever 失敗` が出る → フォールバック成功

---

## 8. 既知の制限と将来課題

| 課題 | 現状 | 将来対応 |
|------|------|---------|
| 同一発話の鸚鵡返し | Phase 1 では検出なし (ユーザー発話が過去の同じ発話を引くと LLM が「先ほどもお答えしましたが…」のような応答になる可能性) | Phase 4 で重複除去 |
| スコア正規化の精度 | min-max は外れ値に弱い | Phase 2 以降に z-score など検討 |
| C2 API 非同期化 | 現状 httpx の同期クライアントを使用 | 将来 asyncio.gather で並行化 |
| キャラごとの RAG フィルタ | 全キャラ共通に検索 | Phase 3 で `character` パラメータ追加検討 |
| ストリーム制限 | `stream_id` 指定可だが L2 から渡していない | 適切に stream_id を伝播させる |

---

## 9. 関連ドキュメント

- [Coral Chronicle 設計](./coral-chronicle.md) — C2 側の `GET /retrieve` 実装と sqlite-vec ロードマップ
- [Lab Lounge 設計](./lab-lounge.md) — L2 全体アーキテクチャ
- [System 設計](./system.md) — サービス間連携とガードレール
- Sprint: Axis B — 配信演出・会話基盤強化 (Notion)
- Sprint: Grounded E2E v1 (Notion) — LocalRetriever が導入された経緯
