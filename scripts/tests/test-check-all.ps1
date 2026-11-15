# check-all.ps1 と結果の読み取りのテスト。uv / pnpm / node は偽物で受ける。本物のテストは流さない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
. (Join-Path $script:ScriptsDir "lib/check-results.ps1")

$script:CheckAll = Join-Path $script:ScriptsDir "check-all.ps1"

# pytest が実際に出す junit の形（失敗 / setup のエラー / スキップ / 日本語を含むパラメータ / 収集の失敗）。
$script:JunitAllPass = @'
<?xml version="1.0" encoding="utf-8"?><testsuites name="pytest tests"><testsuite name="pytest" errors="0" failures="0" skipped="1" tests="2" time="0.1"><testcase classname="tests.test_a" name="test_ok" time="0.001" /><testcase classname="tests.test_a" name="test_skip" time="0.000"><skipped type="pytest.skip" message="skip">skip</skipped></testcase></testsuite></testsuites>
'@
$script:JunitWithFailures = @'
<?xml version="1.0" encoding="utf-8"?><testsuites name="pytest tests"><testsuite name="pytest" errors="2" failures="2" skipped="0" tests="5" time="0.1"><testcase classname="tests.test_a" name="test_ok" time="0.001" /><testcase classname="tests.test_a" name="test_fail" time="0.001"><failure message="assert 1 == 2">assert 1 == 2</failure></testcase><testcase classname="tests.test_a" name="test_setup_error" time="0.001"><error message="failed on setup">boom</error></testcase><testcase classname="tests.test_b.TestGroup" name="test_param[あ]" time="0.001"><failure message="x">x</failure></testcase><testcase classname="" name="tests.test_broken" time="0.000"><error message="collection failure">ImportError</error></testcase></testsuite></testsuites>
'@

function ConvertTo-VitestReport {
    <#
    .SYNOPSIS
        vitest の json レポートの形を作る。

    .PARAMETER Root
        テストファイルの根（vitest は絶対パスを出す）。

    .PARAMETER FailFile
        テストが失敗するファイルにするか。

    .PARAMETER LoadFailure
        読み込みに失敗するファイルを足すか。

    .OUTPUTS
        string
    #>
    param([string]$Root, [switch]$FailFile, [switch]$LoadFailure)

    $root = $Root -replace '\\', '/'
    $results = [System.Collections.Generic.List[object]]::new()
    $results.Add(@{
        name = "$root/src/__tests__/a.test.ts"
        status = $(if ($FailFile) { "failed" } else { "passed" })
        message = ""
        assertionResults = @(
            @{ fullName = "group passes"; status = "passed" },
            @{ fullName = "group second"; status = $(if ($FailFile) { "failed" } else { "passed" }) }
        )
    })
    if ($LoadFailure) {
        $results.Add(@{ name = "$root/src/__tests__/broken.test.ts"; status = "failed"; message = "Failed to load url"; assertionResults = @() })
    }
    return @{ success = -not ($FailFile -or $LoadFailure); testResults = $results.ToArray() } | ConvertTo-Json -Depth 6
}

function ConvertTo-VitestSkipReport {
    <#
    .SYNOPSIS
        指定の status の assertion を並べた vitest の json レポートを作る。

    .PARAMETER Root
        テストファイルの根。

    .PARAMETER Statuses
        assertion の status の一覧。

    .OUTPUTS
        string
    #>
    param([string]$Root, [string[]]$Statuses)
    $assertions = @(for ($i = 0; $i -lt $Statuses.Count; $i++) { @{ fullName = "group case $i"; status = $Statuses[$i] } })
    $file = @{ name = "$($Root -replace '\\', '/')/src/__tests__/a.test.ts"; status = "passed"; message = ""; assertionResults = $assertions }
    return @{ success = $true; testResults = @($file) } | ConvertTo-Json -Depth 6
}

$script:KnownTscOutput = @"
src/events.ts(82,19): error TS2352: Conversion of type 'Record<string, unknown>' to type 'TtsDonePayload' may be a mistake
  Type 'Record<string, unknown>' is missing the following properties
src/events.ts(122,19): error TS2352: Conversion of type 'Record<string, unknown>' to type 'BubbleUpdatePayload' may be a mistake
  Type 'Record<string, unknown>' is missing the following properties
src/schema.ts(42,30): error TS2769: No overload matches this call.
  The last overload gave the following error.
"@

# ─── 結果の読み取り ───────────────────────────────────────────

Invoke-TestCase "pytest-junit-collects-failures-and-errors" {
    $path = Join-Path (New-TestSandbox) "junit.xml"
    Set-Content -LiteralPath $path -Value $script:JunitWithFailures -Encoding UTF8
    $parsed = Get-PytestFailureId -Path $path -Repo "l2"
    Assert-Equal 5 $parsed.TestCount
    $ids = @($parsed.FailureIds)
    Assert-Equal 4 $ids.Count
    Assert-True ("l2::pytest::tests.test_a::test_fail" -in $ids)
    Assert-True ("l2::pytest::tests.test_a::test_setup_error" -in $ids)
    Assert-True ("l2::pytest::tests.test_b.TestGroup::test_param[あ]" -in $ids)
    Assert-True ("l2::pytest::tests.test_broken" -in $ids) "収集の失敗は classname が空"
}

Invoke-TestCase "pytest-junit-skips-are-not-failures" {
    $path = Join-Path (New-TestSandbox) "junit.xml"
    Set-Content -LiteralPath $path -Value $script:JunitAllPass -Encoding UTF8
    $parsed = Get-PytestFailureId -Path $path -Repo "c2"
    Assert-Equal 2 $parsed.TestCount
    Assert-Equal 1 $parsed.SkippedCount
    Assert-Equal 0 @($parsed.FailureIds).Count
}

Invoke-TestCase "vitest-json-collects-failures-with-relative-paths" {
    $sandbox = New-TestSandbox
    $path = Join-Path $sandbox "vitest.json"
    Set-Content -LiteralPath $path -Value (ConvertTo-VitestReport -Root $sandbox -FailFile) -Encoding UTF8
    $parsed = Get-VitestFailureId -Path $path -Repo "v2" -RootDir $sandbox
    Assert-Equal 2 $parsed.TestCount
    Assert-Equal "v2::vitest::src/__tests__/a.test.ts::group second" @($parsed.FailureIds)[0]
    Assert-Equal 1 @($parsed.FailureIds).Count "ファイルの status と二重に数えない"
}

Invoke-TestCase "vitest-load-failure-is-a-failure" {
    $sandbox = New-TestSandbox
    $path = Join-Path $sandbox "vitest.json"
    Set-Content -LiteralPath $path -Value (ConvertTo-VitestReport -Root $sandbox -LoadFailure) -Encoding UTF8
    $parsed = Get-VitestFailureId -Path $path -Repo "v2" -RootDir $sandbox
    Assert-Equal "v2::vitest::src/__tests__/broken.test.ts::(load)" @($parsed.FailureIds)[0]
}

Invoke-TestCase "vitest-json-counts-pending-skipped-and-todo" {
    $sandbox = New-TestSandbox
    $path = Join-Path $sandbox "vitest.json"
    Set-Content -LiteralPath $path -Value (ConvertTo-VitestSkipReport -Root $sandbox -Statuses @("passed", "pending", "skipped", "todo")) -Encoding UTF8
    $parsed = Get-VitestFailureId -Path $path -Repo "v2" -RootDir $sandbox
    Assert-Equal 4 $parsed.TestCount
    Assert-Equal 3 $parsed.SkippedCount
    Assert-Equal 0 @($parsed.FailureIds).Count
}

Invoke-TestCase "tsc-output-ignores-line-numbers-and-counts-repeats" {
    $ids = @(Get-TscFailureId -Text $script:KnownTscOutput -Repo "v2")
    Assert-Equal 3 $ids.Count
    Assert-Equal "v2::typecheck::src/events.ts::TS2352#1" $ids[0]
    Assert-Equal "v2::typecheck::src/events.ts::TS2352#2" $ids[1]
    Assert-Equal "v2::typecheck::src/schema.ts::TS2769#1" $ids[2]

    $moved = $script:KnownTscOutput -replace '\(82,19\)', '(99,1)'
    Assert-Equal "v2::typecheck::src/events.ts::TS2352#1" @(Get-TscFailureId -Text $moved -Repo "v2")[0] "行が動いても同じ ID"
}

Invoke-TestCase "tsc-output-without-errors-is-empty" {
    Assert-Equal 0 @(Get-TscFailureId -Text "" -Repo "v2").Count
    Assert-Equal "v2::typecheck::(global)::TS5083#1" @(Get-TscFailureId -Text "error TS5083: Cannot read file" -Repo "v2")[0]
}

Invoke-TestCase "node-engine-ranges" {
    foreach ($case in @(
        @("v26.13.0", ">=24", $true),
        @("v23.9.0", ">=24", $false),
        @("v24.0.0", ">=24.0.0", $true),
        @("v24.0.0", ">24", $false),
        @("v26.13.0", "<27", $true),
        @("v27.0.0", "<27", $false),
        @("v26.13.0", "26", $true),
        @("v25.0.0", "26", $false),
        @("v26.13.0", "26.x", $true),
        @("v26.13.0", "26.13", $true),
        @("v26.14.0", "26.13", $false),
        @("v26.13.1", "^26.13.0", $true),
        @("v27.0.0", "^26.13.0", $false),
        @("v26.13.9", "~26.13.0", $true),
        @("v26.14.0", "~26.13.0", $false),
        @("v26.13.0", ">=24 <27", $true),
        @("v27.1.0", ">=24 <27", $false),
        @("v20.1.0", "^18 || ^20", $true),
        @("v22.0.0", "^18 || ^20", $false)
    )) {
        Assert-Equal $case[2] (Test-NodeEngineRange -Version $case[0] -Range $case[1]) "$($case[0]) / $($case[1])"
    }
}

Invoke-TestCase "node-engine-unreadable-range-is-null" {
    Assert-Equal $null (Test-NodeEngineRange -Version "v26.13.0" -Range "lts/*")
    Assert-Equal $null (Test-NodeEngineRange -Version "not-a-version" -Range ">=24")
}

Invoke-TestCase "failure-set-comparison" {
    $comparison = Compare-FailureSet -Actual @("a", "b") -Known @("b", "c")
    Assert-Equal "a" @($comparison.New)[0]
    Assert-Equal "c" @($comparison.Resolved)[0]
    Assert-Equal "b" @($comparison.Expected)[0]

    $empty = Compare-FailureSet -Actual @() -Known @()
    Assert-Equal 0 @($empty.New).Count
    Assert-Equal 0 @($empty.Resolved).Count
}

Invoke-TestCase "known-failures-rejects-bad-shapes" {
    $path = Join-Path (New-TestSandbox) "known.json"
    '{"l2":[],"c2":[],"v2":[]}' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Read-KnownFailureId -Path $path } "ws がない"
    '{"l2":[{"why":"x"}],"c2":[],"v2":[],"ws":[]}' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Read-KnownFailureId -Path $path } "id がない"
    '{"l2":[{"id":"c2::x"}],"c2":[],"v2":[],"ws":[]}' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Read-KnownFailureId -Path $path } "別のリポの ID"
    'not json' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Read-KnownFailureId -Path $path } "JSON でない"
}

# ─── check-all.ps1 全体 ───────────────────────────────────────

function New-CheckFixture {
    <#
    .SYNOPSIS
        偽のリポジトリと、偽のツールの振る舞いを用意する。

    .PARAMETER L2Junit
        L2 の pytest が出す junit。空なら結果ファイルを作らない。

    .PARAMETER L2ExitCode
        L2 の pytest の終了コード。

    .PARAMETER VitestFail
        vitest を失敗させる。

    .PARAMETER VitestExit
        vitest の終了コード（VitestFail なしのとき）。

    .PARAMETER VitestReport
        vitest のレポートの本文。空なら成否に合わせて作る。

    .PARAMETER NoVitestReport
        vitest に結果ファイルを書かせない。

    .PARAMETER TscOutput
        pnpm typecheck の標準出力。

    .PARAMETER TscExit
        pnpm typecheck の終了コード。

    .PARAMETER NodeVersion
        node -v の出力。

    .PARAMETER NodeExit
        node -v の終了コード。

    .PARAMETER Engines
        package.json の engines.node。空なら書かない。

    .PARAMETER Known
        既知の失敗（既定は V2 の型エラー 3 件）。

    .PARAMETER UvLockExit
        uv lock --check の終了コード。

    .PARAMETER DockerInfoExit
        docker info の終了コード（0 以外は Docker が動いていない）。

    .PARAMETER ComposeUpExit
        redis-test の compose up の終了コード。

    .OUTPUTS
        PSCustomObject（Dir, RepoRoot, V2Dir, ReportDir, KnownPath, Scenario）
    #>
    param(
        [string]$L2Junit = $script:JunitAllPass,
        [int]$L2ExitCode = 0,
        [switch]$VitestFail,
        [int]$VitestExit = 0,
        [string]$VitestReport = "",
        [switch]$NoVitestReport,
        [string]$TscOutput = $script:KnownTscOutput,
        [int]$TscExit = 2,
        [string]$NodeVersion = "v26.13.0",
        [int]$NodeExit = 0,
        [string]$Engines = ">=24",
        [hashtable]$Known = $null,
        [int]$UvLockExit = 0,
        [int]$DockerInfoExit = 0,
        [int]$ComposeUpExit = 0
    )

    $sandbox = New-TestSandbox
    $repoRoot = Join-Path $sandbox "repos"
    foreach ($repo in @("aibyss-lab-lounge", "aibyss-coral-chronicle", "aibyss-nautilus-v2")) {
        New-Item -ItemType Directory -Force -Path (Join-Path $repoRoot $repo) | Out-Null
    }
    $v2Dir = Join-Path $repoRoot "aibyss-nautilus-v2"
    $package = @{ name = "fixture" }
    if ($Engines) {
        $package["engines"] = @{ node = $Engines }
    }
    $package | ConvertTo-Json | Set-Content -LiteralPath (Join-Path $v2Dir "package.json") -Encoding UTF8

    $fixtures = Join-Path $sandbox "fixtures"
    New-Item -ItemType Directory -Force -Path $fixtures | Out-Null
    $c2JunitPath = Join-Path $fixtures "c2.xml"
    $vitestPath = Join-Path $fixtures "vitest.json"
    Set-Content -LiteralPath $c2JunitPath -Value $script:JunitAllPass -Encoding UTF8
    $vitestBody = if ($VitestReport) { $VitestReport } else { ConvertTo-VitestReport -Root $v2Dir -FailFile:$VitestFail }
    Set-Content -LiteralPath $vitestPath -Value $vitestBody -Encoding UTF8

    $l2Rule = @{ match = "pytest .*l2-pytest\.xml"; exit = $L2ExitCode; stdout = "==== 999 passed in 0.1s ====`n" }
    if ($L2Junit) {
        $l2JunitPath = Join-Path $fixtures "l2.xml"
        Set-Content -LiteralPath $l2JunitPath -Value $L2Junit -Encoding UTF8
        $l2Rule["copy_from"] = $l2JunitPath
        $l2Rule["copy_to_arg"] = "--junitxml=(.+)"
    }

    $vitestRule = @{ match = "^test --reporter=json"; exit = $(if ($VitestFail) { 1 } else { $VitestExit }) }
    if (-not $NoVitestReport) {
        $vitestRule["copy_from"] = $vitestPath
        $vitestRule["copy_to_arg"] = "--outputFile=(.+)"
    }

    $captureEnv = @(
        "PYTHON_DOTENV_DISABLED", "DOTENV_CONFIG_PATH", "REDIS_URL", "REDIS_STREAM_KEY", "LANGSMITH_TRACING", "ANTHROPIC_BASE_URL", "OPENAI_BASE_URL",
        "PYTEST_ADDOPTS", "PYTEST_PLUGINS", "NODE_OPTIONS", "C2_EMBEDDING_MODEL", "C2_DB_PATH", "V2_HUD_PORT", "V2_HUD_HOST", "L2_C2_URL", "L2_ENABLE_RAG", "AIBYSS_NOT_C2_NAME",
        "REDIS_TEST_URL", "AIBYSS_REQUIRE_REDIS_TEST"
    )
    $scenario = New-FakeToolScenario -Directory $sandbox -CaptureEnv $captureEnv -Rules @{
        uv     = @(
            $l2Rule,
            @{ match = "pytest .*c2-pytest\.xml"; copy_from = $c2JunitPath; copy_to_arg = "--junitxml=(.+)" },
            @{ match = "^lock --check"; exit = $UvLockExit }
        )
        node   = @(@{ match = "^-v"; stdout = "$NodeVersion`n"; exit = $NodeExit })
        pnpm   = @(
            @{ match = "^typecheck --pretty false"; exit = $TscExit; stdout = $TscOutput },
            $vitestRule
        )
        # C2 か V2 を流すと、統合テスト用の redis-test を起動して最後に消す（本物の docker には触らない）。
        docker = @(
            @{ match = "^info"; stdout = "29.0.0`n"; exit = $DockerInfoExit },
            @{ match = "^compose --profile test up "; exit = $ComposeUpExit },
            @{ match = "^compose --profile test rm "; exit = 0 }
        )
    }

    if ($null -eq $Known) {
        $Known = @{
            l2 = @(); c2 = @(); ws = @()
            v2 = @(
                @{ id = "v2::typecheck::src/events.ts::TS2352#1" },
                @{ id = "v2::typecheck::src/events.ts::TS2352#2" },
                @{ id = "v2::typecheck::src/schema.ts::TS2769#1" }
            )
        }
    }
    $knownPath = Join-Path $sandbox "known.json"
    $Known | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $knownPath -Encoding UTF8

    return [pscustomobject]@{ Dir = $sandbox; RepoRoot = $repoRoot; V2Dir = $v2Dir; ReportDir = (Join-Path $sandbox "report"); KnownPath = $knownPath; Scenario = $scenario }
}

function Invoke-CheckAll {
    <#
    .SYNOPSIS
        偽のツールで check-all.ps1 を流す（pwsh のテストは含めない）。

    .PARAMETER Fixture
        New-CheckFixture の結果。

    .PARAMETER Only
        流すリポ。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Report）
    #>
    param($Fixture, [string]$Only = "l2,c2,v2")

    $environment = Get-FakeToolEnvironment -Scenario $Fixture.Scenario
    $result = Invoke-ChildScript -ScriptPath $script:CheckAll -Environment $environment -Arguments @(
        "-Only", $Only, "-RepoRoot", $Fixture.RepoRoot, "-KnownFailuresPath", $Fixture.KnownPath, "-ReportDir", $Fixture.ReportDir
    )
    $reportPath = Join-Path $Fixture.ReportDir "report.json"
    $report = if (Test-Path -LiteralPath $reportPath) { Get-Content -LiteralPath $reportPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = "$($result.StdOut)`n$($result.StdErr)"; Report = $report }
}

function Assert-NewFailure {
    <#
    .SYNOPSIS
        exit 1 で、その ID が既知にない失敗として出ていることを確かめる。

    .PARAMETER Run
        Invoke-CheckAll の結果。

    .PARAMETER Id
        失敗の ID。
    #>
    param($Run, [string]$Id)
    Assert-Equal 1 $Run.ExitCode $Run.Text
    Assert-True ($Id -in @($Run.Report.new)) "$Id がありません: $(@($Run.Report.new) -join ' | ')"
}

function Set-StaleReport {
    <#
    .SYNOPSIS
        前回の実行の良い結果を ReportDir に置く。

    .PARAMETER ReportDir
        結果を置くディレクトリ。

    .PARAMETER Name
        ファイル名。

    .PARAMETER Body
        本文。
    #>
    param([string]$ReportDir, [string]$Name, [string]$Body)
    New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
    Set-Content -LiteralPath (Join-Path $ReportDir $Name) -Value $Body -Encoding UTF8
}

Invoke-TestCase "all-known-exits-0" {
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True $run.Report.ok
    Assert-Equal 3 @($run.Report.expected).Count
    Assert-Equal 0 @($run.Report.new).Count
}

Invoke-TestCase "runs-the-expected-commands" {
    $fixture = New-CheckFixture
    [void](Invoke-CheckAll -Fixture $fixture)
    $uv = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv")
    Assert-Equal 2 @($uv | Where-Object { $_.joined -match '^run --frozen --all-extras pytest ' }).Count "L2 と C2 の pytest"
    Assert-Equal 2 @($uv | Where-Object { $_.joined -eq "lock --check" }).Count "L2 と C2 の lock"
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "node").Count
    $pnpm = @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "pnpm")
    Assert-Equal 1 @($pnpm | Where-Object { $_.joined -match '^typecheck' }).Count
    $vitestCall = @($pnpm | Where-Object { $_.joined -match '^test' })
    Assert-Equal 1 $vitestCall.Count
    # pnpm が引用し直してもパスが壊れないよう、バックスラッシュを渡さない。
    Assert-NotMatch $vitestCall[0].joined '--outputFile=\S*\\'
}

Invoke-TestCase "children-get-the-isolated-environment" {
    $fixture = New-CheckFixture
    $environment = Get-FakeToolEnvironment -Scenario $fixture.Scenario -Extra @{
        REDIS_URL = "redis://192.0.2.1:6379"; REDIS_STREAM_KEY = "aibyss:events"; ANTHROPIC_BASE_URL = "http://192.0.2.1:9"
        # 調査で立てたまま残っていると、流れるテストが黙って減り、一部だけで PASS になる。
        PYTEST_ADDOPTS = "-k only_this_one"; PYTEST_PLUGINS = "no_such_plugin"; NODE_OPTIONS = "--max-old-space-size=1"
        # run スクリプトを流したシェルに残ると、サービスの設定がテストの結果を変える。
        C2_EMBEDDING_MODEL = "voyage-3.5"; C2_DB_PATH = "data/c2.db"; V2_HUD_PORT = "13200"; V2_HUD_HOST = "192.0.2.1"
        L2_C2_URL = "http://192.0.2.1:9"; L2_ENABLE_RAG = "true"
        AIBYSS_NOT_C2_NAME = "kept"
    }
    [void](Invoke-ChildScript -ScriptPath $script:CheckAll -Environment $environment -Arguments @(
        "-Only", "l2,v2", "-RepoRoot", $fixture.RepoRoot, "-KnownFailuresPath", $fixture.KnownPath, "-ReportDir", $fixture.ReportDir
    ))
    # WHY: docker は redis-test の起動と片付けに使うだけで、テストを流す子ではない（環境を絞る対象の外）。
    $calls = @(Read-FakeToolCalls -Scenario $fixture.Scenario | Where-Object { $_.tool -ne "docker" })
    Assert-True ($calls.Count -ge 4)
    foreach ($call in $calls) {
        Assert-Equal "1" $call.env.PYTHON_DOTENV_DISABLED "$($call.tool) $($call.joined)"
        # V2 の dotenv/config には PYTHON_DOTENV_DISABLED が効かない。手元の .env の代わりに、ないファイルを読ませる。
        Assert-True $call.env.DOTENV_CONFIG_PATH "$($call.tool) $($call.joined)"
        Assert-False (Test-Path -LiteralPath $call.env.DOTENV_CONFIG_PATH) "存在しないファイルを指す"
        Assert-Equal "redis://127.0.0.1:6" $call.env.REDIS_URL
        Assert-Equal $null $call.env.REDIS_STREAM_KEY
        Assert-Equal $null $call.env.ANTHROPIC_BASE_URL
        Assert-Equal "false" $call.env.LANGSMITH_TRACING
        foreach ($name in @("PYTEST_ADDOPTS", "PYTEST_PLUGINS", "NODE_OPTIONS", "C2_EMBEDDING_MODEL", "C2_DB_PATH", "V2_HUD_PORT", "V2_HUD_HOST", "L2_C2_URL", "L2_ENABLE_RAG")) {
            Assert-Equal $null $call.env.$name "$name を子へ渡さない: $($call.tool) $($call.joined)"
        }
        Assert-Equal "kept" $call.env.AIBYSS_NOT_C2_NAME "接頭辞が違う名前は外さない"
    }
}

Invoke-TestCase "redis-test-is-started-for-c2-and-v2-and-removed-after-the-tests" {
    # 統合テストは実の Redis を使う。本番の redis には触らず、test の profile の redis-test だけを起動して消す。
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    $calls = @(Read-FakeToolCalls -Scenario $fixture.Scenario)
    $docker = @($calls | Where-Object { $_.tool -eq "docker" })
    $up = @($docker | Where-Object { $_.joined -match '^compose .*\bup\b' })
    Assert-Equal 1 $up.Count
    Assert-Match $up[0].joined '^compose --profile test up -d --wait .*\bredis-test$'
    $rm = @($docker | Where-Object { $_.joined -match '^compose .*\brm\b' })
    Assert-Equal 1 $rm.Count
    Assert-Match $rm[0].joined '^compose --profile test rm -sf redis-test$'
    # 名前を挙げずに止めると、同じ compose の本番の redis まで止まる。
    foreach ($call in $docker) {
        Assert-NotMatch $call.joined '\b(down|stop)\b' $call.joined
    }
    # 起動はテストの前、片付けはテストの後。
    $tools = @($calls | ForEach-Object { $_.tool })
    $firstTest = [array]::FindIndex([string[]]$tools, [Predicate[string]] { param($t) $t -in @("uv", "pnpm", "node") })
    $lastTest = [array]::FindLastIndex([string[]]$tools, [Predicate[string]] { param($t) $t -in @("uv", "pnpm", "node") })
    Assert-True ([array]::IndexOf($calls, $up[0]) -lt $firstTest) "起動がテストより後です"
    Assert-True ([array]::IndexOf($calls, $rm[0]) -gt $lastTest) "片付けがテストより前です"
}

Invoke-TestCase "children-get-the-redis-test-url-only-when-it-started" {
    # 親に残った宛先は渡さない。別の Redis を指したまま流すと、テストの FLUSHDB がその Redis を消す。
    $fixture = New-CheckFixture
    $environment = Get-FakeToolEnvironment -Scenario $fixture.Scenario -Extra @{ REDIS_TEST_URL = "redis://192.0.2.1:1/0"; AIBYSS_REQUIRE_REDIS_TEST = "0" }
    [void](Invoke-ChildScript -ScriptPath $script:CheckAll -Environment $environment -Arguments @(
        "-Only", "l2,c2,v2", "-RepoRoot", $fixture.RepoRoot, "-KnownFailuresPath", $fixture.KnownPath, "-ReportDir", $fixture.ReportDir
    ))
    $children = @(Read-FakeToolCalls -Scenario $fixture.Scenario | Where-Object { $_.tool -in @("uv", "pnpm") })
    Assert-True ($children.Count -ge 4)
    foreach ($call in $children) {
        Assert-Equal "redis://127.0.0.1:16379/0" $call.env.REDIS_TEST_URL "$($call.tool) $($call.joined)"
        Assert-Equal "1" $call.env.AIBYSS_REQUIRE_REDIS_TEST "$($call.tool) $($call.joined)"
    }

    $failed = New-CheckFixture -DockerInfoExit 1
    $environment = Get-FakeToolEnvironment -Scenario $failed.Scenario -Extra @{ REDIS_TEST_URL = "redis://192.0.2.1:1/0"; AIBYSS_REQUIRE_REDIS_TEST = "1" }
    [void](Invoke-ChildScript -ScriptPath $script:CheckAll -Environment $environment -Arguments @(
        "-Only", "c2,v2", "-RepoRoot", $failed.RepoRoot, "-KnownFailuresPath", $failed.KnownPath, "-ReportDir", $failed.ReportDir
    ))
    $children = @(Read-FakeToolCalls -Scenario $failed.Scenario | Where-Object { $_.tool -in @("uv", "pnpm") })
    Assert-True ($children.Count -ge 2)
    foreach ($call in $children) {
        Assert-Equal $null $call.env.REDIS_TEST_URL "$($call.tool) $($call.joined)"
        Assert-Equal $null $call.env.AIBYSS_REQUIRE_REDIS_TEST "$($call.tool) $($call.joined)"
    }
}

Invoke-TestCase "without-docker-the-integration-tests-are-a-failure" {
    # Docker がないと統合テストは skip になる。黙って緑にしない。
    $fixture = New-CheckFixture -DockerInfoExit 1
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-NewFailure -Run $run -Id "ws::redis-test::not-run"
    Assert-Match $run.Text '統合テストは流れません'
    # 起動していないので、片付けもしない。テストそのものは流す。
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose' }).Count
    Assert-True (@(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "uv").Count -ge 2)
}

Invoke-TestCase "failed-redis-test-start-is-a-failure-and-is-cleaned-up" {
    # 起動しかけたコンテナを残さない。
    $fixture = New-CheckFixture -ComposeUpExit 1
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-NewFailure -Run $run -Id "ws::redis-test::not-run"
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose --profile test rm -sf redis-test$' }).Count
}

Invoke-TestCase "l2-only-run-does-not-touch-docker" {
    # 統合テストがあるのは C2 と V2 だけ。
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture -Only "l2"
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario -Tool "docker").Count
}

Invoke-TestCase "parent-shell-environment-is-unchanged" {
    $fixture = New-CheckFixture
    $resultPath = Join-Path $fixture.Dir "after.json"
    $wrapperPath = Join-Path $fixture.Dir "wrapper.ps1"
    $wrapper = @"
`$env:REDIS_URL = 'shell-redis'
`$env:REDIS_STREAM_KEY = 'shell-stream'
`$env:PYTHON_DOTENV_DISABLED = `$null
& '$script:CheckAll' -Only l2,v2 -RepoRoot '$($fixture.RepoRoot)' -KnownFailuresPath '$($fixture.KnownPath)' -ReportDir '$($fixture.ReportDir)'
`$after = [ordered]@{ code = `$LASTEXITCODE; REDIS_URL = `$env:REDIS_URL; REDIS_STREAM_KEY = `$env:REDIS_STREAM_KEY; PYTHON_DOTENV_DISABLED = `$env:PYTHON_DOTENV_DISABLED }
`$after | ConvertTo-Json | Set-Content -LiteralPath '$resultPath' -Encoding UTF8
exit 0
"@
    Set-Content -LiteralPath $wrapperPath -Value $wrapper -Encoding UTF8
    [void](Invoke-ChildScript -ScriptPath $wrapperPath -Environment (Get-FakeToolEnvironment -Scenario $fixture.Scenario))
    $after = Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-Equal 0 $after.code
    Assert-Equal "shell-redis" $after.REDIS_URL
    Assert-Equal "shell-stream" $after.REDIS_STREAM_KEY
    Assert-Equal $null $after.PYTHON_DOTENV_DISABLED
}

Invoke-TestCase "new-failure-exits-1-regardless-of-stdout-wording" {
    # 標準出力は「全部通った」と言っていても、junit を信じる。
    $fixture = New-CheckFixture -L2Junit $script:JunitWithFailures -L2ExitCode 0
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-True ("l2::pytest::tests.test_a::test_fail" -in @($run.Report.new))
    Assert-Match $run.Text '\[NEW\]\s+l2::pytest::tests\.test_a::test_fail'
}

Invoke-TestCase "known-failure-still-failing-is-accepted" {
    $known = @{
        l2 = @(
            @{ id = "l2::pytest::tests.test_a::test_fail" },
            @{ id = "l2::pytest::tests.test_a::test_setup_error" },
            @{ id = "l2::pytest::tests.test_b.TestGroup::test_param[あ]" },
            @{ id = "l2::pytest::tests.test_broken" }
        )
        c2 = @(); ws = @()
        v2 = @(
            @{ id = "v2::typecheck::src/events.ts::TS2352#1" },
            @{ id = "v2::typecheck::src/events.ts::TS2352#2" },
            @{ id = "v2::typecheck::src/schema.ts::TS2769#1" }
        )
    }
    $fixture = New-CheckFixture -L2Junit $script:JunitWithFailures -L2ExitCode 1 -Known $known
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 7 @($run.Report.expected).Count
}

Invoke-TestCase "resolved-known-failure-left-in-the-list-exits-1" {
    $known = @{
        l2 = @(@{ id = "l2::pytest::tests.test_a::already_fixed" })
        c2 = @(); ws = @()
        v2 = @(
            @{ id = "v2::typecheck::src/events.ts::TS2352#1" },
            @{ id = "v2::typecheck::src/events.ts::TS2352#2" },
            @{ id = "v2::typecheck::src/schema.ts::TS2769#1" }
        )
    }
    $fixture = New-CheckFixture -Known $known
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-True ("l2::pytest::tests.test_a::already_fixed" -in @($run.Report.resolved))
    Assert-Match $run.Text '\[RESOLVED\]'
}

Invoke-TestCase "known-failures-of-other-repos-are-not-resolved-by-a-narrow-run" {
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture -Only "c2"
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 0 @($run.Report.resolved).Count "V2 を流していないので V2 の既知は解消扱いにしない"
}

Invoke-TestCase "new-type-error-exits-1" {
    $known = @{ l2 = @(); c2 = @(); ws = @(); v2 = @(@{ id = "v2::typecheck::src/events.ts::TS2352#1" }, @{ id = "v2::typecheck::src/schema.ts::TS2769#1" }) }
    $fixture = New-CheckFixture -Known $known
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("v2::typecheck::src/events.ts::TS2352#2" -in @($run.Report.new)) "同じコードでも 2 つ目は新しい失敗"
}

Invoke-TestCase "missing-junit-is-a-failure" {
    $fixture = New-CheckFixture -L2Junit ""
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-True ("l2::pytest::no-report" -in @($run.Report.new))
}

Invoke-TestCase "stale-junit-is-not-read-as-this-run" {
    # 前回の良い結果が残っていても、今回書かれなければ流れなかったものとして扱う。
    $fixture = New-CheckFixture -L2Junit ""
    Set-StaleReport -ReportDir $fixture.ReportDir -Name "l2-pytest.xml" -Body $script:JunitAllPass
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "l2::pytest::no-report"
}

Invoke-TestCase "pytest-interrupted-is-a-failure-even-with-a-clean-report" {
    $fixture = New-CheckFixture -L2ExitCode 2
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("l2::pytest::exit-2" -in @($run.Report.new))
}

Invoke-TestCase "pytest-exit-1-without-failures-is-a-failure" {
    $fixture = New-CheckFixture -L2ExitCode 1
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("l2::pytest::exit-1-without-failures" -in @($run.Report.new))
}

Invoke-TestCase "pytest-with-no-tests-is-a-failure" {
    $empty = '<?xml version="1.0" encoding="utf-8"?><testsuites name="pytest tests"><testsuite name="pytest" errors="0" failures="0" skipped="0" tests="0" time="0.0" /></testsuites>'
    $fixture = New-CheckFixture -L2Junit $empty -L2ExitCode 5
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("l2::pytest::no-tests" -in @($run.Report.new))
}

Invoke-TestCase "pytest-with-only-skips-is-a-failure" {
    # conftest の skip の条件を誤ると、1 件も流れないまま pytest は exit 0 を返す。
    $allSkipped = '<?xml version="1.0" encoding="utf-8"?><testsuites name="pytest tests"><testsuite name="pytest" errors="0" failures="0" skipped="2" tests="2" time="0.1"><testcase classname="tests.test_a" name="test_a" time="0.000"><skipped type="pytest.skip" message="skip">skip</skipped></testcase><testcase classname="tests.test_a" name="test_b" time="0.000"><skipped type="pytest.skip" message="skip">skip</skipped></testcase></testsuite></testsuites>'
    $fixture = New-CheckFixture -L2Junit $allSkipped
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "l2::pytest::no-tests"
}

Invoke-TestCase "vitest-with-only-skips-is-a-failure" {
    $fixture = New-CheckFixture -VitestReport (ConvertTo-VitestSkipReport -Root "fixture" -Statuses @("skipped", "pending", "todo"))
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::vitest::no-tests"
}

Invoke-TestCase "skip-counts-are-shown-and-reported" {
    # 全件 skip でない限り失敗にはしない。増えたことに気づけるよう、件数を出す。
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text '2 件中 \(skip 1 件\) 失敗 0 件'
    $pytest = @($run.Report.steps | Where-Object { $_.repo -eq "l2" -and $_.tool -eq "pytest" })[0]
    Assert-Equal 2 $pytest.tests
    Assert-Equal 1 $pytest.skipped
    $vitest = @($run.Report.steps | Where-Object { $_.repo -eq "v2" -and $_.tool -eq "vitest" })[0]
    Assert-Equal 2 $vitest.tests
    Assert-Equal 0 $vitest.skipped
}

Invoke-TestCase "outdated-lock-is-a-failure" {
    $fixture = New-CheckFixture -UvLockExit 1
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("l2::uv-lock::outdated" -in @($run.Report.new))
    Assert-True ("c2::uv-lock::outdated" -in @($run.Report.new))
}

Invoke-TestCase "vitest-failure-is-a-failure" {
    $fixture = New-CheckFixture -VitestFail
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode
    Assert-True ("v2::vitest::src/__tests__/a.test.ts::group second" -in @($run.Report.new))
}

Invoke-TestCase "stale-vitest-report-is-not-read-as-this-run" {
    $fixture = New-CheckFixture -NoVitestReport
    Set-StaleReport -ReportDir $fixture.ReportDir -Name "v2-vitest.json" -Body (ConvertTo-VitestReport -Root $fixture.V2Dir)
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::vitest::no-report"
}

Invoke-TestCase "vitest-without-any-tests-is-a-failure" {
    $fixture = New-CheckFixture -VitestReport '{"success":true,"numTotalTests":0,"testResults":[]}'
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::vitest::no-tests"
}

Invoke-TestCase "vitest-exit-1-with-all-passed-is-a-failure" {
    # unhandled rejection は全 assertion が passed のまま exit 1 になる。見分けられるのは終了コードだけ。
    $fixture = New-CheckFixture -VitestExit 1
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::vitest::exit-1"
}

Invoke-TestCase "typecheck-crash-without-readable-lines-is-a-failure" {
    # 既知が空のときに、読める行がないまま落ちたものを緑にしない。
    $known = @{ l2 = @(); c2 = @(); ws = @(); v2 = @() }
    $fixture = New-CheckFixture -TscOutput "FATAL ERROR: heap out of memory`n" -TscExit 134 -Known $known
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::typecheck::exit-134"
}

Invoke-TestCase "old-node-is-a-failure" {
    $fixture = New-CheckFixture -NodeVersion "v18.20.0"
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-True ("v2::node::engines" -in @($run.Report.new))
}

Invoke-TestCase "unreadable-engines-is-a-failure" {
    # 読めない範囲を「満たす」と扱わない。
    $fixture = New-CheckFixture -Engines "lts/*"
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::node::engines-unreadable"
}

Invoke-TestCase "node-version-that-exits-non-zero-is-a-failure" {
    $fixture = New-CheckFixture -NodeExit 1
    Assert-NewFailure -Run (Invoke-CheckAll -Fixture $fixture) -Id "v2::node::unreadable"
}

Invoke-TestCase "no-engines-field-is-only-noted" {
    $fixture = New-CheckFixture -Engines ""
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'engines\.node なし'
}

Invoke-TestCase "missing-tool-is-a-failure" {
    $fixture = New-CheckFixture
    # PATH に偽のコマンドも本物もなければ、緑にせず失敗にする。
    $emptyDir = New-TestSandbox
    $environment = Get-FakeToolEnvironment -Scenario $fixture.Scenario -Extra @{ PATH = $emptyDir }
    $result = Invoke-ChildScript -ScriptPath $script:CheckAll -Environment $environment -Arguments @(
        "-Only", "c2", "-RepoRoot", $fixture.RepoRoot, "-KnownFailuresPath", $fixture.KnownPath, "-ReportDir", $fixture.ReportDir
    )
    Assert-Equal 1 $result.ExitCode "$($result.StdOut)`n$($result.StdErr)"
    $report = Get-Content -LiteralPath (Join-Path $fixture.ReportDir "report.json") -Raw -Encoding UTF8 | ConvertFrom-Json
    Assert-True ("c2::pytest::tool-missing" -in @($report.new))
}

Invoke-TestCase "malformed-known-failures-exits-1" {
    $fixture = New-CheckFixture
    "not json" | Set-Content -LiteralPath $fixture.KnownPath -Encoding UTF8
    $run = Invoke-CheckAll -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '既知の失敗の一覧を読めません'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "読めないまま流さない"
}

Invoke-TestCase "unknown-repo-in-only-exits-1" {
    $fixture = New-CheckFixture
    $run = Invoke-CheckAll -Fixture $fixture -Only "l2,typo"
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text 'typo'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count
}

Invoke-TestCase "empty-only-exits-1" {
    # 1 つも流さないまま「失敗 0 件」の PASS を返さない。呼び出し元の変数が空のときに起きる。
    foreach ($only in @("", ",", "  ", " , ")) {
        $fixture = New-CheckFixture
        $run = Invoke-CheckAll -Fixture $fixture -Only $only
        Assert-Equal 1 $run.ExitCode "[$only] $($run.Text)"
        Assert-Match $run.Text '\[FAIL\] -Only に流すリポがありません'
        Assert-NotMatch $run.Text 'PASS'
        Assert-Equal 0 @(Read-FakeToolCalls -Scenario $fixture.Scenario).Count "[$only]"
    }
}

# pwsh のテストの手順は、写しの check-all.ps1 と偽の run-all.ps1 で確かめる（本物だと再帰になる）。
function New-WsCheckCopy {
    <#
    .SYNOPSIS
        check-all.ps1 と lib の写し、偽の run-all.ps1 を置く。

    .PARAMETER RunnerBody
        偽の run-all.ps1 の本文。

    .OUTPUTS
        PSCustomObject（Script, KnownPath, ReportDir）
    #>
    param([string]$RunnerBody)
    $sandbox = New-TestSandbox
    $scriptsDir = Join-Path (Join-Path $sandbox "aibyss-workspace") "scripts"
    New-Item -ItemType Directory -Force -Path (Join-Path $scriptsDir "tests") | Out-Null
    Copy-Item -LiteralPath $script:CheckAll -Destination $scriptsDir
    Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "lib") -Destination $scriptsDir -Recurse
    Set-Content -LiteralPath (Join-Path (Join-Path $scriptsDir "tests") "run-all.ps1") -Value "param([string]`$ResultPath)`n$RunnerBody" -Encoding UTF8
    $knownPath = Join-Path $sandbox "known.json"
    '{"l2":[],"c2":[],"v2":[],"ws":[]}' | Set-Content -LiteralPath $knownPath -Encoding UTF8
    return [pscustomobject]@{ Script = (Join-Path $scriptsDir "check-all.ps1"); KnownPath = $knownPath; ReportDir = (Join-Path $sandbox "report") }
}

Invoke-TestCase "ws-tests-pass" {
    $copy = New-WsCheckCopy -RunnerBody "'{""total"":3,""failed"":[]}' | Set-Content -LiteralPath `$ResultPath -Encoding UTF8; exit 0"
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Only", "ws", "-KnownFailuresPath", $copy.KnownPath, "-ReportDir", $copy.ReportDir)
    Assert-Equal 0 $result.ExitCode $result.StdOut
}

Invoke-TestCase "ws-test-failure-is-reported-by-id" {
    $copy = New-WsCheckCopy -RunnerBody "'{""total"":3,""failed"":[""test-x::case""]}' | Set-Content -LiteralPath `$ResultPath -Encoding UTF8; exit 1"
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Only", "ws", "-KnownFailuresPath", $copy.KnownPath, "-ReportDir", $copy.ReportDir)
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut 'ws::pwsh::test-x::case'
}

Invoke-TestCase "ws-tests-without-a-result-file-fail" {
    $copy = New-WsCheckCopy -RunnerBody "exit 0"
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Only", "ws", "-KnownFailuresPath", $copy.KnownPath, "-ReportDir", $copy.ReportDir)
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut 'ws::pwsh::no-report'
}

Invoke-TestCase "stale-ws-result-is-not-read-as-this-run" {
    $copy = New-WsCheckCopy -RunnerBody "exit 0"
    Set-StaleReport -ReportDir $copy.ReportDir -Name "ws-pwsh.json" -Body '{"total":3,"failed":[]}'
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Only", "ws", "-KnownFailuresPath", $copy.KnownPath, "-ReportDir", $copy.ReportDir)
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut 'ws::pwsh::no-report'
}

Invoke-TestCase "ws-exit-1-without-failed-names-is-a-failure" {
    $copy = New-WsCheckCopy -RunnerBody "'{""total"":3,""failed"":[]}' | Set-Content -LiteralPath `$ResultPath -Encoding UTF8; exit 1"
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Only", "ws", "-KnownFailuresPath", $copy.KnownPath, "-ReportDir", $copy.ReportDir)
    Assert-Equal 1 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut 'ws::pwsh::exit-1'
}

Complete-TestFile -ResultPath $ResultPath
