"""observe.py (配信の振り返りの道具) のテスト。

LangSmith は偽の client で受け、C2 の取得は差し替えるので、どこへも通信しない。
`.env` も読まない。テストのデータはすべて作り物。

後半の SdkContractTest は、入っている実物の SDK に、observe.py が使う引数と項目名が
今もあるかを型の定義で確かめる (client は作らないので通信しない)。
langsmith が入っていない環境ではスキップする。

標準の unittest だけで動く。test-observe.ps1 が L2 の .venv の Python で流す。
"""

from __future__ import annotations

import contextlib
import importlib.util
import inspect
import io
import os
import sys
import tempfile
import typing
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from types import SimpleNamespace
from unittest import mock


def _load_observe():
    """scripts/observe.py をモジュールとして読み込む (パッケージではないのでパスから読む)。"""
    path = Path(__file__).resolve().parents[1] / "observe.py"
    spec = importlib.util.spec_from_file_location("observe_under_test", path)
    module = importlib.util.module_from_spec(spec)
    # dataclass は、定義元のモジュールが sys.modules にあることを前提にする。
    sys.modules[spec.name] = module
    spec.loader.exec_module(module)
    return module


observe = _load_observe()

PROJECT_ID = "11111111-1111-1111-1111-111111111111"
HOST = "https://langsmith.invalid"
T0 = datetime(2026, 1, 2, 3, 4, 5, tzinfo=timezone.utc)


def make_run(run_id, **fields):
    """runs.query が返す run の作り物を作る。指定しない項目は、SDK と同じく None。"""
    values = dict(
        id=run_id,
        name="turn",
        start_time=T0,
        end_time=T0 + timedelta(milliseconds=1500),
        inputs=None,
        outputs=None,
        error=None,
        metadata=None,
        trace_id=f"trace-{run_id}",
        app_path=f"/o/org/projects/p/proj/r/{run_id}",
    )
    values.update(fields)
    return SimpleNamespace(**values)


def make_ask(run_id, target="mimi"):
    """ask_character ツールの子 run の作り物を作る。"""
    return make_run(
        run_id,
        name="ask_character_tool",
        inputs={"character_slug": target, "question": "作り物の質問"},
        outputs={"output": "作り物の返事"},
    )


class FakePaginator:
    """SDK のページ送りの代わり。

    実物と同じく、async for は全ページを回し、await は最初の 1 ページしか返さない。
    fail_after のページ数を返したあとは、例外を投げる。
    """

    def __init__(self, pages, fail_after=None):
        self.pages = pages
        self.fail_after = fail_after

    def __await__(self):
        async def first():
            return SimpleNamespace(items=self.pages[0] if self.pages else [])

        return first().__await__()

    async def __aiter__(self):
        for index, page in enumerate(self.pages):
            if index == self.fail_after:
                raise RuntimeError("page failed")
            for item in page:
                yield item


class FakeClient:
    """observe.py が使う分だけを持つ LangSmith の Client の代わり。"""

    def __init__(self, root_pages=(), children=None, project_error=None, root_fail_after=None):
        """振る舞いを決める。

        Args:
            root_pages: root run のページの並び。
            children: trace_id ごとの、子 run のページの並び。値が例外なら、その取得は失敗する。
            project_error: project を引くときに投げる例外。
            root_fail_after: root run を何ページ返したあとで失敗するか。
        """
        self._host_url = HOST
        self.root_pages = list(root_pages)
        self.children = children or {}
        self.project_error = project_error
        self.root_fail_after = root_fail_after
        self.queries = []
        self.project_names = []
        self.runs = SimpleNamespace(query=self._query)

    def read_project(self, *, project_name):
        self.project_names.append(project_name)
        if self.project_error:
            raise self.project_error
        return SimpleNamespace(id=PROJECT_ID)

    def _query(self, **kwargs):
        self.queries.append(kwargs)
        if kwargs.get("is_root"):
            return FakePaginator(self.root_pages, self.root_fail_after)
        pages = self.children.get(kwargs.get("trace_id"), [])
        if isinstance(pages, Exception):
            raise pages
        return FakePaginator(pages)


class ObserveTestCase(unittest.TestCase):
    """main() を、偽の client と一時ディレクトリで流すための土台。"""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.output = Path(tmp.name) / "report.md"

        # 手元の鍵や .env がテストに混ざらないようにする。
        env = mock.patch.dict(os.environ)
        env.start()
        self.addCleanup(env.stop)
        for name in ("LANGSMITH_API_KEY", "LANGCHAIN_API_KEY", "LANGSMITH_PROJECT"):
            os.environ.pop(name, None)
        os.environ["LANGSMITH_API_KEY"] = "fake-key"
        self.patch("load_dotenv", None)
        self.c2_calls = []
        self.patch("fetch_c2_events", lambda url, since: self.c2_calls.append(url) or [])

    def patch(self, name, value):
        """observe のモジュール変数を、テストの間だけ差し替える。"""
        patcher = mock.patch.object(observe, name, value)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_main(self, client, *args):
        """偽の client で main() を流し、(終了コード, stderr, レポートの本文か None) を返す。"""
        if client is not None:
            self.patch("LangSmithClient", lambda: client)
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = observe.main(["--output", str(self.output), *args])
        report = self.output.read_text(encoding="utf-8") if self.output.exists() else None
        return code, stderr.getvalue(), report


class FetchTest(ObserveTestCase):
    def test_passes_project_period_root_only_and_selects(self):
        client = FakeClient(root_pages=[[make_run("a")]])
        before = datetime.now(timezone.utc)
        code, _, _ = self.run_main(client, "--project", "demo", "--since", "2h")
        after = datetime.now(timezone.utc)

        self.assertEqual(code, 0)
        self.assertEqual(client.project_names, ["demo"])
        root, child = client.queries
        self.assertEqual(root["project_ids"], [PROJECT_ID])
        self.assertIs(root["is_root"], True)
        self.assertNotIn("trace_id", root)
        self.assertTrue(before - timedelta(hours=2) <= root["min_start_time"] <= after - timedelta(hours=2))
        self.assertEqual(child["project_ids"], [PROJECT_ID])
        self.assertEqual(child["trace_id"], "trace-a")
        self.assertNotIn("is_root", child)
        # 省くとサーバは直近 1 日しか探さない。
        self.assertEqual(child["min_start_time"], root["min_start_time"])
        expected = {
            "ID", "NAME", "START_TIME", "END_TIME", "INPUTS",
            "OUTPUTS", "ERROR", "METADATA", "TRACE_ID", "APP_PATH",
        }
        self.assertEqual(set(root["selects"]), expected)
        self.assertEqual(set(child["selects"]), expected)

    def test_reads_every_page_of_roots_and_children(self):
        client = FakeClient(
            root_pages=[[make_run("a")], [make_run("b")]],
            children={"trace-b": [[make_ask("c1", "mimi")], [make_ask("c2", "sakura")]]},
        )
        code, _, report = self.run_main(client)

        self.assertEqual(code, 0)
        self.assertIn("- ターン数: 2", report)
        self.assertIn("ask_character 総呼び出し数: **2**", report)
        self.assertIn("→ **mimi**", report)
        self.assertIn("→ **sakura**", report)

    def test_maps_the_fields_into_the_report(self):
        root = make_run(
            "a",
            name="作り物のターン",
            metadata={"speaker_slug": "chisame"},
            inputs={"text": "作り物の入力"},
            outputs={"final_text": "作り物の出力"},
            error="作り物のエラー",
        )
        client = FakeClient(root_pages=[[root]], children={"trace-a": [[make_ask("c")]]})
        _, _, report = self.run_main(client)

        for expected in (
            "— chisame",
            "- run name: `作り物のターン`",
            "- duration: 1500 ms",
            "- input: `作り物の入力`",
            "- output: `作り物の出力`",
            "❌ エラー: 作り物のエラー",
            f"- [LangSmith run]({HOST}/o/org/projects/p/proj/r/a)",
            f"[run]({HOST}/o/org/projects/p/proj/r/c)",
        ):
            self.assertIn(expected, report)


def make_turn(run_id, *, hint="octamaid", answer="作り物の答え", **fields):
    """L2 の 1 ターンの root run を、L2 が実際に送る形で作る。

    入力も出力もパイプラインの状態で、text はどちらもルカの発話。話し手 (character_slug) は、
    始まりの時点では空で、出力の側に決まった値が入る。答えは llm_text。
    """
    utterance = "作り物の発話"
    values = dict(
        name="LangGraph",
        inputs={"text": utterance, "character_slug": "", "speaker_hint": hint, "llm_text": ""},
        outputs={"text": utterance, "character_slug": hint, "speaker_hint": hint, "llm_text": answer},
    )
    return make_run(run_id, **{**values, **fields})


def make_partner(run_id, **fields):
    """協働先の応答の root run を、L2 が実際に送る形で作る (状態は messages だけ)。"""
    values = dict(name="LangGraph", inputs={"messages": ["作り物"]}, outputs={"messages": ["作り物"]})
    return make_run(run_id, **{**values, **fields})


class LabLoungeTurnTest(ObserveTestCase):
    """L2 が送る形の記録を、ターンとして正しく読めるか。"""

    def test_shows_who_answered_and_what_was_answered(self):
        client = FakeClient(root_pages=[[make_turn("a")]], children={"trace-a": [[make_ask("c")]]})
        _, _, report = self.run_main(client)

        self.assertIn("— octamaid", report)
        self.assertIn("| 1 | octamaid | → | mimi |", report)
        self.assertIn("- input: `作り物の発話`", report)
        self.assertIn("- output: `作り物の答え`", report)

    def test_looks_for_summaries_in_the_answer(self):
        client = FakeClient(root_pages=[[make_turn("a", answer="ミミさんによると、作り物です")]])
        _, _, report = self.run_main(client)
        self.assertIn("要約フレーズ検出ターン数: **1 / 1**", report)

    def test_a_turn_that_stopped_midway_shows_who_was_called(self):
        client = FakeClient(root_pages=[[make_turn("a", hint="chisame", outputs=None, error="作り物のエラー")]])
        _, _, report = self.run_main(client)
        self.assertIn("— chisame", report)

    def test_the_partner_is_not_counted_as_a_turn(self):
        client = FakeClient(root_pages=[[make_partner("p"), make_turn("a")]], children={"trace-a": [[make_ask("c")]]})
        code, _, report = self.run_main(client)

        self.assertEqual(code, 0)
        self.assertIn("- ターン数: 1\n", report)
        self.assertIn("ask_character を使ったターン数: **1 / 1**", report)
        self.assertIn("協働先の応答: 1 件、うちエラー **0**", report)

    def test_an_error_in_the_partner_is_not_lost(self):
        partner = make_partner("p", outputs=None, error="作り物の協働先のエラー")
        _, _, report = self.run_main(FakeClient(root_pages=[[partner, make_turn("a")]]))

        self.assertIn("エラー発生ターン数: **0 / 1**", report)
        self.assertIn("協働先の応答: 1 件、うちエラー **1**", report)
        self.assertIn(f"❌ 作り物の協働先のエラー ([run]({HOST}/o/org/projects/p/proj/r/p))", report)

    def test_only_a_partner_does_not_read_as_no_records(self):
        """期間の始まりがターンの途中に当たると、協働先の記録だけが入る。"""
        _, _, report = self.run_main(FakeClient(root_pages=[[make_partner("p")]]))
        self.assertIn("- ターン数: 0\n", report)
        self.assertNotIn("この期間の記録は 0 件", report)


class FailureTest(ObserveTestCase):
    def assert_no_report(self, client, reason):
        """終了コード 1、理由は stderr、レポートは無し、を確かめる。"""
        code, err, report = self.run_main(client)
        self.assertEqual(code, 1)
        self.assertIn(reason, err)
        self.assertIsNone(report, "取れていないのにレポートを書いた")

    def test_project_not_found(self):
        client = FakeClient(project_error=LookupError("Project demo not found"))
        self.assert_no_report(client, "Project demo not found")

    def test_root_query_fails(self):
        self.assert_no_report(FakeClient(root_pages=[[make_run("a")]], root_fail_after=0), "page failed")

    def test_root_query_fails_on_a_later_page(self):
        client = FakeClient(root_pages=[[make_run("a")], [make_run("b")]], root_fail_after=1)
        self.assert_no_report(client, "page failed")

    def test_client_cannot_be_created(self):
        def broken():
            raise ValueError("bad config")

        self.patch("LangSmithClient", broken)
        self.assert_no_report(None, "bad config")

    def test_langsmith_is_not_installed(self):
        self.patch("LangSmithClient", None)
        self.assert_no_report(None, "langsmith パッケージが見つかりません")

    def test_children_of_some_turns_fail(self):
        client = FakeClient(
            root_pages=[[make_run("a"), make_run("b"), make_run("c", trace_id=None)]],
            children={"trace-a": [[make_ask("x")]], "trace-b": RuntimeError("child failed")},
        )
        code, err, report = self.run_main(client)

        self.assertEqual(code, 1)
        self.assertIn("child failed", err)
        warning = "子の記録を取れなかったターン: 2 件（ask_character の数は、実際より少なく出ている）"
        self.assertIn(warning, report)
        self.assertLess(report.index(warning), report.index("## 1. サマリ"))
        sections = report.split("## 4. ターン詳細")[1].split("### ")[1:]
        marked = ["子の記録を取れなかった" in s for s in sections]
        self.assertEqual(marked, [False, True, True])
        # trace_id の無い root では、条件なしの取得をしない。
        self.assertEqual([q.get("trace_id") for q in client.queries], [None, "trace-a", "trace-b"])

    def test_missing_children_do_not_read_as_no_calls(self):
        client = FakeClient(root_pages=[[make_run("a")]], children={"trace-a": RuntimeError("x")})
        _, _, report = self.run_main(client)
        self.assertIn("呼び出しの有無は分からない", report)
        self.assertNotIn("シナリオによっては期待動作", report)


class NormalEndTest(ObserveTestCase):
    def test_zero_runs(self):
        code, _, report = self.run_main(FakeClient(root_pages=[[]]))
        self.assertEqual(code, 0)
        self.assertIn("この期間の記録は 0 件", report)
        self.assertIn("LANGSMITH_TRACING", report)
        self.assertNotIn("取っていない", report)

    def test_no_api_key(self):
        os.environ.pop("LANGSMITH_API_KEY")
        client = FakeClient()
        code, err, report = self.run_main(client)
        self.assertEqual(code, 0)
        self.assertIn("未設定", err)
        self.assertIn("LangSmith: 取っていない（鍵が無い）", report)
        self.assertNotIn("この期間の記録は 0 件", report)
        self.assertEqual(client.project_names, [])
        self.assertEqual(client.queries, [])
        self.assertEqual(len(self.c2_calls), 1)

    def test_success_has_no_warning(self):
        code, _, report = self.run_main(FakeClient(root_pages=[[make_run("a")]]))
        self.assertEqual(code, 0)
        for text in ("子の記録を取れなかった", "取っていない", "この期間の記録は 0 件"):
            self.assertNotIn(text, report)


@unittest.skipUnless(observe.LangSmithClient, "langsmith が入っていない")
class SdkContractTest(unittest.TestCase):
    """実物の SDK の形が変わったら気づくためのテスト。client は作らないので通信しない。"""

    def used_query_arguments(self):
        """observe.py が runs.query に実際に渡す引数の名前を集める。"""
        client = FakeClient(root_pages=[[make_run("a")]])
        with mock.patch.object(observe, "LangSmithClient", lambda: client), \
                mock.patch.dict(os.environ), contextlib.redirect_stdout(io.StringIO()):
            observe.fetch_runs("demo", T0)
        return {name for query in client.queries for name in query}

    def test_query_accepts_the_arguments(self):
        from langsmith.resources.runs.runs import AsyncRunsResource

        parameters = inspect.signature(AsyncRunsResource.query).parameters
        self.assertLessEqual(self.used_query_arguments(), set(parameters))

    def test_selects_and_fields_exist(self):
        from langsmith.types.run import Run
        from langsmith.types.run_select_field import RunSelectField

        self.assertLessEqual(set(observe.RUN_SELECTS), set(typing.get_args(RunSelectField)))
        self.assertLessEqual({name.lower() for name in observe.RUN_SELECTS}, set(Run.model_fields))

    def test_client_members_exist_and_are_not_deprecated(self):
        client_class = observe.LangSmithClient
        from langsmith.resources.runs.runs import AsyncRunsResource

        for name in ("runs", "_host_url"):
            self.assertIsInstance(inspect.getattr_static(client_class, name), property, name)
        self.assertIn("project_name", inspect.signature(client_class.read_project).parameters)

        def is_deprecated(function):
            # SDK の deprecated() は、_beta_decorator の中の包み関数に差し替える。
            code = function.__code__
            return code.co_filename.endswith("_beta_decorator.py") and code.co_name.endswith("sync_wrapper")

        self.assertFalse(is_deprecated(client_class.read_project))
        self.assertFalse(is_deprecated(AsyncRunsResource.query))
        # 見分け方そのものが効いていることを、非推奨と分かっている関数で確かめる (消えたら飛ばす)。
        if hasattr(client_class, "list_runs"):
            self.assertTrue(is_deprecated(client_class.list_runs))


@unittest.skipUnless(importlib.util.find_spec("lab_lounge"), "L2 (lab_lounge) が入っていない")
class LabLoungeContractTest(unittest.TestCase):
    """make_turn の形が、いまの L2 と合っているか。L2 のパイプラインの状態の型から確かめる。"""

    def test_the_turn_has_the_fields_we_read(self):
        from lab_lounge.graph import PipelineGraphState

        self.assertLessEqual(set(make_turn("a").inputs), set(PipelineGraphState.__annotations__))


if __name__ == "__main__":
    unittest.main()
