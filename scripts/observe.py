"""
observe.py — A.I.byss Suite 配信ドライラン観測スクリプト v0.1

LangSmith trace + C2 timeline から配信ドライランの客観指標を抽出し、
Markdown レポートを生成する。

【目的】
軸 3 (演出品質) の評価で、人手で判断できない以下の指標を機械化する:
  - ask_character 呼び出し一覧 (caller / target / latency)
  - 要約フレーズ混入検出 (Skills collaborate.md のガードレール検証)
  - ターンごとのレイテンシ分布
  - C2 イベント時系列 (bubble.update / tts.done の順序)

主観評価 (口調自然さ / 同期感 / テンポ) は人間 (ルカ) が担当し、
本スクリプトはその裏付けとなる客観データを提供する。

【実行】
4 リポを並列に置いた親ディレクトリ (例: `repos/`) にいる状態を前提とする:
    repos/
      aibyss-workspace/
      aibyss-lab-lounge/
      aibyss-coral-chronicle/
      aibyss-nautilus-v2/

PowerShell から直接 (L2 の uv 環境で実行):
  cd aibyss-lab-lounge
  uv run --extra obs python ../aibyss-workspace/scripts/observe.py --mode dev

ラッパースクリプト経由 (推奨、cd 不要):
  ./aibyss-workspace/scripts/aibyss.ps1 observe dev

【出力】
  aibyss-workspace/reports/observe-{YYYYMMDD-HHMMSS}.md
  (LangSmith run URL 付きのターン詳細 / 要約検出 / C2 イベント表)

【終了コード】
  0 = レポートを書けた (鍵が無くて LangSmith を取らなかった場合と、記録が 0 件の場合を含む)
  1 = LangSmith の記録を取れなかった。
      root run の取得に失敗した (project が無いなど) ときはレポートを書かない。
      子の run だけ取れなかったターンがあるときは、その旨を書いたレポートを残す。
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import re
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

# Windows のコードページ依存で日本語が文字化けするのを防ぐため、
# stdout/stderr を UTF-8 に再設定する (Python 3.7+)。
for _stream in (sys.stdout, sys.stderr):
    if hasattr(_stream, "reconfigure"):
        try:
            _stream.reconfigure(encoding="utf-8")
        except Exception:
            pass

# ── optional 依存 (L2 の obs extra から借りる) ─────────────────
try:
    from langsmith import Client as LangSmithClient
except ImportError:
    LangSmithClient = None

try:
    import httpx
except ImportError:
    httpx = None

try:
    from dotenv import load_dotenv
except ImportError:
    load_dotenv = None


# ─── 要約フレーズパターン ──────────────────────────────────────
# Skills collaborate.md は「相手の発言を要約・繰り返ししない」と明記している。
# LLM が従っているかを応答テキストから検出する。
# パターンは AITuber 名 + 報告調の動詞句。誤検出はあり得るので、検出時は
# 「該当応答」を出力してルカが文脈を見て判断する前提。
SUMMARIZATION_PATTERNS = [
    r"(?:ちさめ|ミミ|さくら|オクタメイド|ルカ)(?:さん|様)?によると",
    r"(?:ちさめ|ミミ|さくら|オクタメイド|ルカ)(?:さん|様)?(?:が|は)(?:言って|話して|語って)(?:いま|ま)した",
    r"聞いて(?:きまし|まいりまし|来まし)た",
    r"こう(?:言|話)って(?:いま|ま)した",
    r"(?:ちさめ|ミミ|さくら|オクタメイド|ルカ)(?:さん|様)?の(?:言う|お)(?:通り|っしゃる)",
]


# ─── データクラス ─────────────────────────────────────────────


@dataclass
class AskCharacterCall:
    """ask_character ツール 1 回の呼び出し情報。"""
    target: str = ""
    question: str = ""
    response: str = ""
    start_time: datetime | None = None
    duration_ms: float = 0.0
    error: str | None = None
    run_url: str = ""


@dataclass
class TurnSummary:
    """1 ターン (LangSmith root run) のサマリ。"""
    run_id: str = ""
    run_url: str = ""
    name: str = ""
    start_time: datetime | None = None
    duration_ms: float = 0.0
    input_text: str = ""
    output_text: str = ""
    speaker_slug: str = ""
    ask_character_calls: list[AskCharacterCall] = field(default_factory=list)
    summarization_hits: list[str] = field(default_factory=list)
    error: str | None = None
    # 子の run を取れなかったターンは True。ask_character が 0 回でも「呼んでいない」とは言えない。
    children_missing: bool = False
    # 協働先の応答の記録なら True。ターンではないので、レポートでは別に数える。
    is_partner: bool = False


class LangSmithFetchError(Exception):
    """root run を取れず、ターンが何件あったのか分からないことを表す。

    WHY: 空のリストを返すと「記録が 0 件」と区別できないため、例外にして呼び出し元を止める。
    """


# ─── LangSmith からの取得 ─────────────────────────────────────


# runs.query で受け取る項目。指定しない項目は返らない (何も指定しないと id だけ) ので、
# このスクリプトが読むものはすべて並べる。APP_PATH は LangSmith の画面の URL を作るのに使う。
RUN_SELECTS = [
    "ID",
    "NAME",
    "START_TIME",
    "END_TIME",
    "INPUTS",
    "OUTPUTS",
    "ERROR",
    "METADATA",
    "TRACE_ID",
    "APP_PATH",
]


def fetch_runs(
    project: str,
    since: datetime,
    api_key: str | None = None,
) -> list[TurnSummary]:
    """LangSmith から指定期間の root run を取得し TurnSummary に変換する。

    Args:
        project: LangSmith の project 名。
        since: この時刻以降に始まった run を対象にする。
        api_key: LangSmith の API キー。省略時は SDK が環境変数から読む。

    Returns:
        ターンの一覧 (新しい順)。記録が無ければ空のリスト。
        子の run を取れなかったターンは children_missing が True になる。
        協働先の応答の記録も混ざって入り、is_partner が True になる。

    Raises:
        LangSmithFetchError: langsmith が入っていない、project が見つからない、
            root run の取得に失敗した、などでターンの一覧を作れないとき。
    """
    if LangSmithClient is None:
        raise LangSmithFetchError(
            "langsmith パッケージが見つかりません。`uv run --extra obs` で実行してください。"
        )

    # LangSmith SDK は環境変数 LANGSMITH_API_KEY または LANGCHAIN_API_KEY を読む。
    # 明示的に渡された場合はそれを使う。
    if api_key:
        os.environ["LANGSMITH_API_KEY"] = api_key

    print(
        f"[observe] LangSmith から root run を取得中 "
        f"(project={project}, since={since.isoformat()})..."
    )
    try:
        client = LangSmithClient()
        # runs.query は project 名を受け付けないので、先に id を引く。
        project_id = str(client.read_project(project_name=project).id)
        # runs.query は非同期の API。非同期の接続はイベントループをまたげないので、
        # root と子の取得を 1 回の asyncio.run にまとめる。
        return asyncio.run(_fetch_turns(client, project_id, since))
    except Exception as exc:
        raise LangSmithFetchError(
            f"LangSmith の記録を取得できませんでした (project={project}): "
            f"{type(exc).__name__}: {exc}"
        ) from exc


async def _query_runs(client: Any, **params: Any) -> list[Any]:
    """client.runs.query の結果を、続きのページも含めて全部集める。

    Args:
        client: LangSmith の Client。
        **params: runs.query に渡す条件 (selects はここで足す)。

    Returns:
        run のリスト。途中のページで失敗した場合は例外になり、部分的な結果は返さない。
    """
    # await すると最初の 1 ページしか取れないので、async for で回して次のページも読む。
    return [run async for run in client.runs.query(selects=list(RUN_SELECTS), **params)]


async def _fetch_turns(client: Any, project_id: str, since: datetime) -> list[TurnSummary]:
    """root run と、その子の run を取得して TurnSummary を組み立てる。

    Args:
        client: LangSmith の Client。
        project_id: 対象 project の UUID。
        since: この時刻以降に始まった run を対象にする。

    Returns:
        ターンの一覧。

    Raises:
        Exception: root run の取得に失敗したとき (SDK の例外がそのまま出る)。
            子の run の失敗は例外にせず、ターンに印を付けて続ける。
    """
    # min_start_time を省くとサーバは直近 1 日しか探さないので、必ず渡す (子の取得も同じ)。
    roots = await _query_runs(
        client, project_ids=[project_id], min_start_time=since, is_root=True
    )
    print(f"[observe]   root run = {len(roots)} 件")

    turns: list[TurnSummary] = []
    for root in roots:
        turn = TurnSummary(
            run_id=str(root.id),
            run_url=_run_url(client, root),
            name=root.name or "",
            start_time=root.start_time,
            duration_ms=_calc_duration_ms(root),
            input_text=_extract_input_text(root),
            output_text=_extract_output_text(root),
            speaker_slug=_extract_speaker_slug(root),
            error=root.error if root.error else None,
            is_partner=_is_partner(root),
        )
        if turn.is_partner:
            turns.append(turn)
            continue

        # 同 trace の child run を取得して ask_character ツールを抽出
        try:
            if not root.trace_id:
                # trace_id を渡さないと、project 全体の run が返ってしまう。
                raise ValueError("root run に trace_id がありません")
            children = await _query_runs(
                client,
                project_ids=[project_id],
                min_start_time=since,
                trace_id=root.trace_id,
            )
        except Exception as exc:
            print(
                f"  WARN: child run 取得失敗 (root={root.id}): {type(exc).__name__}: {exc}",
                file=sys.stderr,
            )
            turn.children_missing = True
            children = []

        for child in children:
            cname = child.name or ""
            # ToolNode 経由だと "ask_character_tool"、直接呼出しだと "ask_character"
            if cname in ("ask_character_tool", "ask_character"):
                turn.ask_character_calls.append(
                    _extract_ask_character_call(client, child)
                )

        # 要約フレーズ検出
        if turn.output_text:
            turn.summarization_hits = _detect_summarization(turn.output_text)

        turns.append(turn)

    return turns


def _is_partner(root: Any) -> bool:
    """root run が、ターンではなく、協働先の応答の記録かどうか。

    WHY: 協働先の応答は別のスレッドで動くので、呼び出したターンの子ではなく、別の root run になる
    (入力は messages だけ)。これもターンに数えると、協働のたびにターン数が増え、所要時間の分布もずれる。
    """
    inputs = root.inputs
    return isinstance(inputs, dict) and "messages" in inputs and "text" not in inputs


def _run_url(client: Any, run: Any) -> str:
    """run を LangSmith の画面で開く URL を作る。作れなければ空文字を返す。

    Args:
        client: LangSmith の Client (画面側のホスト名を持つ)。
        run: APP_PATH を指定して取得した run。
    """
    # WHY: runs.query の結果には完成した URL が無い。runs.get_url は 1 件ごとに通信するので、
    # SDK 自身と同じく「画面のホスト + app_path」で組み立てる。
    host = _safe_attr(client, "_host_url")
    path = _safe_attr(run, "app_path")
    return f"{host}{path}" if host and path else ""


def _safe_attr(obj: Any, name: str) -> str:
    """属性が存在しない場合は空文字を返す。"""
    val = getattr(obj, name, "") or ""
    return str(val)


def _calc_duration_ms(run: Any) -> float:
    """run.start_time / end_time から duration_ms を算出。"""
    if run.start_time and run.end_time:
        return (run.end_time - run.start_time).total_seconds() * 1000
    return 0.0


def _extract_input_text(run: Any) -> str:
    """run.inputs から代表的なテキストを抽出 (最大 500 文字)。"""
    inp = run.inputs or {}
    if isinstance(inp, dict):
        for key in ("text", "input", "user_text", "question"):
            if key in inp:
                v = inp[key]
                if isinstance(v, str):
                    return v[:500]
        if "messages" in inp:
            try:
                return json.dumps(inp["messages"], ensure_ascii=False)[:500]
            except Exception:
                return str(inp["messages"])[:500]
    return json.dumps(inp, ensure_ascii=False)[:500] if inp else ""


def _extract_output_text(run: Any) -> str:
    """run.outputs から最終応答テキストを抽出 (最大 1000 文字)。

    WHY llm_text が先: L2 のターンの出力はパイプラインの最後の状態で、答えは llm_text、text はルカの発話。
    text を先に見ると、要約フレーズの検出が答えではなく発話を調べ、いつも「検出無し」になる。
    """
    out = run.outputs or {}
    if isinstance(out, dict):
        for key in ("llm_text", "final_text", "response", "text", "output", "answer"):
            if key in out:
                v = out[key]
                if isinstance(v, str):
                    return v[:1000]
        # LangChain messages 形式
        if "messages" in out:
            msgs = out["messages"]
            if isinstance(msgs, list) and msgs:
                last = msgs[-1]
                if isinstance(last, dict) and "content" in last:
                    return str(last["content"])[:1000]
    elif isinstance(out, str):
        return out[:1000]
    return json.dumps(out, ensure_ascii=False)[:1000] if out else ""


def _extract_speaker_slug(run: Any) -> str:
    """話したキャラクターの slug を取得。分からなければ空文字。

    L2 のターンの入力は、話し手が決まる前の状態なので、character_slug が空文字のまま入っている。
    決まった値は出力の側にある。空の値は「無い」とみなして、次の場所を見る。
    途中で止まって出力が無いターンでは、呼びかけられた相手 (speaker_hint) を使う。
    """
    places = (
        (getattr(run, "metadata", None), ("aibyss.speaker_slug", "speaker_slug", "character_slug")),
        (run.outputs, ("character_slug",)),
        (run.inputs, ("speaker_slug", "character_slug", "speaker_hint")),
    )
    for values, keys in places:
        if isinstance(values, dict):
            for key in keys:
                if values.get(key):
                    return str(values[key])
    return ""


def _extract_ask_character_call(client: Any, child: Any) -> AskCharacterCall:
    """child run から ask_character の引数 / 応答を抽出。

    Args:
        client: LangSmith の Client (URL を作るのに使う)。
        child: ask_character ツールの run。
    """
    inp = child.inputs or {}
    out = child.outputs or {}

    target = ""
    question = ""
    if isinstance(inp, dict):
        target = str(inp.get("character_slug", "") or inp.get("target", ""))
        question = str(inp.get("question", "") or inp.get("input", ""))

    response = ""
    if isinstance(out, dict):
        for key in ("output", "result", "response"):
            if key in out:
                v = out[key]
                response = v if isinstance(v, str) else json.dumps(v, ensure_ascii=False)
                break
    elif isinstance(out, str):
        response = out

    return AskCharacterCall(
        target=target,
        question=question[:300],
        response=response[:300],
        start_time=child.start_time,
        duration_ms=_calc_duration_ms(child),
        error=child.error if child.error else None,
        run_url=_run_url(client, child),
    )


def _detect_summarization(text: str) -> list[str]:
    """要約フレーズを正規表現で検出。マッチした文字列のリストを返す。"""
    hits: list[str] = []
    for pat in SUMMARIZATION_PATTERNS:
        for m in re.finditer(pat, text):
            hits.append(m.group(0))
    return hits


# ─── C2 タイムライン取得 ──────────────────────────────────────


def fetch_c2_events(c2_url: str, since: datetime, max_events: int = 1000) -> list[dict]:
    """C2 から最近のイベントを取得し since 以降にフィルタする。"""
    if httpx is None:
        print("WARN: httpx が無いため C2 取得をスキップ", file=sys.stderr)
        return []

    try:
        resp = httpx.get(
            f"{c2_url}/timeline",
            params={"limit": max_events},
            timeout=10,
        )
        resp.raise_for_status()
        data = resp.json()
    except Exception as exc:
        print(f"WARN: C2 取得失敗 ({c2_url}): {exc}", file=sys.stderr)
        return []

    events = data.get("events", []) if isinstance(data, dict) else []
    filtered: list[dict] = []
    for ev in events:
        ts = ev.get("ts", "")
        try:
            ev_time = datetime.fromisoformat(ts.replace("Z", "+00:00"))
            if ev_time >= since:
                filtered.append(ev)
        except Exception:
            # ts パース失敗は無視 (フォーマット差異)
            filtered.append(ev)
    return filtered


# ─── レポート生成 ────────────────────────────────────────────


def generate_report(
    turns: list[TurnSummary],
    c2_events: list[dict],
    output_path: Path,
    *,
    mode: str,
    since: datetime,
    project: str,
    langsmith_fetched: bool = True,
) -> None:
    """Markdown レポートを書き出す。

    Args:
        turns: LangSmith から作ったターンの一覧 (協働先の応答の記録が混ざっていてよい)。
        c2_events: C2 のイベント。
        output_path: 出力先。
        mode: dev か prod。
        since: 対象期間の始まり。
        project: LangSmith の project 名。
        langsmith_fetched: LangSmith を実際に取りに行ったか。False なら
            「0 件」ではなく「取っていない」と書く。
    """
    output_path.parent.mkdir(parents=True, exist_ok=True)
    partners = [t for t in turns if t.is_partner]
    turns = [t for t in turns if not t.is_partner]

    lines: list[str] = []
    lines.append(f"# A.I.byss 観測レポート ({mode}, since {since.isoformat()})")
    lines.append("")
    # 欠けがあることは、数字を読む前に目に入るよう先頭に書く。
    missing_turns = sum(1 for t in turns if t.children_missing)
    if missing_turns:
        lines.append(
            f"⚠ 子の記録を取れなかったターン: {missing_turns} 件"
            "（ask_character の数は、実際より少なく出ている）"
        )
        lines.append("")
    lines.append(f"- 生成日時: {datetime.now(timezone.utc).isoformat()}")
    lines.append(f"- LangSmith project: `{project}`")
    if not langsmith_fetched:
        lines.append("- LangSmith: 取っていない（鍵が無い）")
    elif not turns and not partners:
        lines.append(
            "- LangSmith: この期間の記録は 0 件"
            "（考えられる理由: 記録がオフ (LANGSMITH_TRACING)、または期間 (--since) が違う）"
        )
    lines.append(f"- ターン数: {len(turns)}")
    lines.append(f"- C2 イベント数: {len(c2_events)}")
    lines.append("")

    # ── 1. サマリ ──
    total_ask = sum(len(t.ask_character_calls) for t in turns)
    turns_with_ask = sum(1 for t in turns if t.ask_character_calls)
    turns_with_summary = sum(1 for t in turns if t.summarization_hits)
    error_turns = sum(1 for t in turns if t.error)

    lines.append("## 1. サマリ")
    lines.append("")
    lines.append(f"- ask_character 総呼び出し数: **{total_ask}**")
    lines.append(f"- ask_character を使ったターン数: **{turns_with_ask} / {len(turns)}**")
    lines.append(f"- 要約フレーズ検出ターン数: **{turns_with_summary} / {len(turns)}** {'⚠' if turns_with_summary else '✓'}")
    lines.append(f"- エラー発生ターン数: **{error_turns} / {len(turns)}**")
    if partners:
        # ターンには数えないが、協働先で起きたエラーはここにしか出ないので、中身も並べる。
        failed = [p for p in partners if p.error]
        lines.append(f"- 協働先の応答: {len(partners)} 件、うちエラー **{len(failed)}**（別の記録になるので、ターンには数えない）")
        for partner in failed:
            link = f" ([run]({partner.run_url}))" if partner.run_url else ""
            lines.append(f"  - ❌ {partner.error[:200].replace(chr(10), ' ')}{link}")
    if turns:
        durs = [t.duration_ms for t in turns if t.duration_ms > 0]
        if durs:
            durs_sorted = sorted(durs)
            avg = sum(durs) / len(durs)
            median = durs_sorted[len(durs_sorted) // 2]
            lines.append(f"- ターンレイテンシ: avg **{avg:.0f} ms** / median **{median:.0f} ms** / max **{max(durs):.0f} ms**")
    if turns:
        ask_durs = [c.duration_ms for t in turns for c in t.ask_character_calls if c.duration_ms > 0]
        if ask_durs:
            avg = sum(ask_durs) / len(ask_durs)
            lines.append(f"- ask_character レイテンシ: avg **{avg:.0f} ms** / max **{max(ask_durs):.0f} ms**")
    lines.append("")

    # ── 2. ask_character 呼び出し一覧 ──
    lines.append("## 2. ask_character 呼び出し一覧")
    lines.append("")
    if total_ask == 0 and missing_turns:
        lines.append("(取れた記録には呼び出し無し — 子の記録が欠けているので、呼び出しの有無は分からない)")
    elif total_ask == 0:
        lines.append("(呼び出し無し — シナリオによっては期待動作)")
    else:
        lines.append("| # | caller | → | target | question (head) | latency | error | trace |")
        lines.append("|---|--------|---|--------|-----------------|---------|-------|-------|")
        idx = 0
        for turn in turns:
            for call in turn.ask_character_calls:
                idx += 1
                caller = turn.speaker_slug or "?"
                q_head = call.question.replace("\n", " ").replace("|", "\\|")[:50]
                err = (call.error or "")[:40].replace("|", "\\|")
                trace = f"[run]({call.run_url})" if call.run_url else "-"
                lines.append(
                    f"| {idx} | {caller} | → | {call.target} | {q_head} | "
                    f"{call.duration_ms:.0f} ms | {err} | {trace} |"
                )
    lines.append("")

    # ── 3. 要約フレーズ検出 ──
    lines.append("## 3. 要約フレーズ検出")
    lines.append("")
    if turns_with_summary == 0:
        lines.append("✓ 検出無し (Skills collaborate.md の指示通り、要約せず自分視点で続いています)")
        lines.append("")
    else:
        lines.append(
            "⚠ 以下のターンで要約フレーズが検出されました。"
            "Skills (collaborate.md) の「相手の発言を要約・繰り返ししない」に違反している可能性があります。"
            "誤検出もあるため、該当応答を読んで判断してください。"
        )
        lines.append("")
        for turn in turns:
            if not turn.summarization_hits:
                continue
            ts = turn.start_time.isoformat() if turn.start_time else ""
            lines.append(f"### {ts} — {turn.speaker_slug or '?'} (run {turn.run_id[:8]})")
            if turn.run_url:
                lines.append(f"- [LangSmith run]({turn.run_url})")
            lines.append(f"- 検出フレーズ: `{', '.join(sorted(set(turn.summarization_hits)))}`")
            lines.append("- 該当応答:")
            lines.append("  ```")
            for line in turn.output_text[:400].split("\n"):
                lines.append(f"  {line}")
            lines.append("  ```")
            lines.append("")

    # ── 4. ターン詳細 ──
    lines.append("## 4. ターン詳細")
    lines.append("")
    if not turns:
        lines.append("(取得無し)")
        lines.append("")
    for i, turn in enumerate(turns, 1):
        ts = turn.start_time.isoformat() if turn.start_time else "-"
        lines.append(f"### {i}. {ts} — {turn.speaker_slug or '?'}")
        if turn.run_url:
            lines.append(f"- [LangSmith run]({turn.run_url})")
        lines.append(f"- run name: `{turn.name}`")
        lines.append(f"- duration: {turn.duration_ms:.0f} ms")
        if turn.children_missing:
            lines.append("- ⚠ 子の記録を取れなかった（このターンの ask_character は数えられていない）")
        in_head = turn.input_text[:120].replace("\n", " ")
        out_head = turn.output_text[:200].replace("\n", " ")
        lines.append(f"- input: `{in_head}`")
        lines.append(f"- output: `{out_head}`")
        if turn.ask_character_calls:
            lines.append(f"- ask_character: {len(turn.ask_character_calls)} 回")
            for call in turn.ask_character_calls:
                lines.append(f"  - → **{call.target}** ({call.duration_ms:.0f} ms): {call.question[:60]}")
        if turn.summarization_hits:
            lines.append(f"- ⚠ 要約フレーズ: {sorted(set(turn.summarization_hits))}")
        if turn.error:
            lines.append(f"- ❌ エラー: {turn.error[:200]}")
        lines.append("")

    # ── 5. C2 イベント時系列 ──
    lines.append("## 5. C2 イベント時系列 (直近 50 件)")
    lines.append("")
    if not c2_events:
        lines.append("(C2 イベント取得無し)")
    else:
        lines.append("| stream_idx | type | ts | speaker | source |")
        lines.append("|-----------|------|----|---------|--------|")
        for ev in c2_events[:50]:
            payload = ev.get("payload", {}) if isinstance(ev.get("payload"), dict) else {}
            speaker = payload.get("speaker", "")
            ts = ev.get("ts", "")[:19]
            lines.append(
                f"| {ev.get('stream_idx', '')} | {ev.get('type', '')} | "
                f"{ts} | {speaker} | {ev.get('source', '')} |"
            )
        if len(c2_events) > 50:
            lines.append("")
            lines.append(f"... 他 {len(c2_events) - 50} 件")
    lines.append("")

    # ── 締め ──
    lines.append("---")
    lines.append("")
    lines.append("**主観評価メモ用**: 以下はルカが配信を聞きながら手で記入する欄。")
    lines.append("- 導入セリフのキャラ口調 (1-5):")
    lines.append("- 並行起動の効果 (待ち時間体感, 1-5):")
    lines.append("- 要約せず自分視点で続いているか (1-5):")
    lines.append("- 立ち絵 / bubble の同期感 (1-5):")
    lines.append("- 全体の聞き心地 (1-5):")
    lines.append("- 自由メモ:")
    lines.append("")

    output_path.write_text("\n".join(lines), encoding="utf-8")
    print(f"[observe] レポート出力: {output_path}")


# ─── CLI ────────────────────────────────────────────────────


def parse_since(since_str: str) -> datetime:
    """30m / 2h / 1d 形式を datetime (UTC) に変換。"""
    m = re.match(r"^(\d+)\s*([mhd])$", since_str.strip())
    if not m:
        raise ValueError(f"--since の形式が不正: {since_str!r} (期待: 30m / 2h / 1d)")
    n, unit = int(m.group(1)), m.group(2)
    delta = {
        "m": timedelta(minutes=n),
        "h": timedelta(hours=n),
        "d": timedelta(days=n),
    }[unit]
    return datetime.now(timezone.utc) - delta


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="A.I.byss Suite 観測スクリプト v0.1",
    )
    parser.add_argument("--mode", choices=["dev", "prod"], default="dev",
                        help="観測対象モード (default: dev)")
    parser.add_argument("--since", default="30m",
                        help="時間窓 (例: 30m, 2h, 1d). default: 30m")
    parser.add_argument("--c2-url", default=None,
                        help="C2 URL (省略時 mode に応じて 8100/8101)")
    parser.add_argument("--project", default=None,
                        help="LangSmith project (省略時 LANGSMITH_PROJECT env)")
    parser.add_argument("--output", default=None,
                        help="出力 Markdown パス (省略時 reports/observe-{ts}.md)")
    parser.add_argument("--env-file", default=None,
                        help=".env ファイル (省略時 L2 の .env を自動探索)")
    args = parser.parse_args(argv)

    # ── .env 読み込み ──
    if load_dotenv:
        env_file = args.env_file
        if not env_file:
            l2_dir = Path(__file__).resolve().parents[2] / "aibyss-lab-lounge"
            cand = l2_dir / ".env"
            if cand.exists():
                env_file = str(cand)
        if env_file and Path(env_file).exists():
            load_dotenv(env_file)
            print(f"[observe] .env 読み込み: {env_file}")
        else:
            print(f"[observe] .env が見つかりません (期待値: {env_file})", file=sys.stderr)

    api_key = os.environ.get("LANGSMITH_API_KEY") or os.environ.get("LANGCHAIN_API_KEY")
    project = args.project or os.environ.get("LANGSMITH_PROJECT", "aibyss-lab-lounge")
    # Windows で localhost が IPv6 (::1) に解決され、
    # サーバが 127.0.0.1 (IPv4 only) で listening しているため接続失敗する問題を回避するため、
    # デフォルトでは 127.0.0.1 を使う。
    c2_url = args.c2_url or (
        "http://127.0.0.1:8101" if args.mode == "dev" else "http://127.0.0.1:8100"
    )
    since = parse_since(args.since)

    print(f"[observe] mode={args.mode}, since={args.since}, c2={c2_url}, project={project}")

    # ── データ収集 ──
    if not api_key:
        print("WARN: LANGSMITH_API_KEY 未設定。LangSmith 取得をスキップします。", file=sys.stderr)
        turns = []
    else:
        try:
            turns = fetch_runs(project=project, since=since, api_key=api_key)
        except LangSmithFetchError as exc:
            # 中身の無いレポートは「記録が無かった」と読めるので、書かずに失敗で終わる。
            print(f"ERROR: {exc}", file=sys.stderr)
            print("ERROR: レポートは書きませんでした。", file=sys.stderr)
            return 1

    c2_events = fetch_c2_events(c2_url, since)

    # ── 出力先 ──
    if args.output:
        output = Path(args.output)
    else:
        output = (
            Path(__file__).resolve().parent.parent
            / "reports"
            / f"observe-{datetime.now().strftime('%Y%m%d-%H%M%S')}.md"
        )

    generate_report(
        turns=turns,
        c2_events=c2_events,
        output_path=output,
        mode=args.mode,
        since=since,
        project=project,
        langsmith_fetched=bool(api_key),
    )
    missing_turns = sum(1 for t in turns if t.children_missing)
    if missing_turns:
        print(
            f"ERROR: 子の記録を取れなかったターンが {missing_turns} 件あります。"
            "レポートの ask_character の数は、実際より少なく出ています。",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
