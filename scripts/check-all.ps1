#Requires -Version 7.5

<#
.SYNOPSIS
    全リポのテストを流し、失敗の集合を既知の失敗と比べて終了コードで返す。

.DESCRIPTION
    配信に関わる変更の前後で流す関門。無料で、外部のサービスに触らない。

    流すもの:
      L2, C2 : uv run --frozen --all-extras pytest / uv lock --check
      V2     : node -v の確認（package.json の engines）/ pnpm typecheck / pnpm test
      WS     : scripts/tests/run-all.ps1（pwsh のテスト）

    C2 か V2 を流すときは、統合テスト用に compose の redis-test（127.0.0.1:16379、tmpfs）を起動し、
    REDIS_TEST_URL と AIBYSS_REQUIRE_REDIS_TEST=1 を子へ渡す。終わったら redis-test だけを止めて消す。
    本番の redis（6379）には触らない。Docker がなく起動できなければ ws::redis-test::not-run を失敗に数える
    （統合テストが黙って skip されたまま緑になるのを防ぐ）。

    判定:
      - 結果は junit と json のファイルで読む。標準出力の文言は見ない
        （tsc には結果ファイルがないので、固定の書式の行だけを読む）
      - 既知にない失敗があれば exit 1
      - 既知なのに失敗しなかったものが残っていても exit 1（直したのに一覧が古いままになるのを防ぐ）
      - 流せなかったもの（ツールがない、結果ファイルがない、時間切れ）も失敗として数える
      - 全件 skip は 1 件も流れていないので失敗として数える。skip の件数は report.json の steps にも出す

    環境の変更は子プロセスにだけ渡す。このスクリプトを流したシェルの環境は変わらない:
      PYTHON_DOTENV_DISABLED=1, DOTENV_CONFIG_PATH は存在しないファイル,
      REDIS_URL は閉じたポート, REDIS_STREAM_KEY は外す,
      LangSmith は止める, 継承した LLM の接続先は外す,
      PYTEST_ADDOPTS, PYTEST_PLUGINS, NODE_OPTIONS と、C2_, V2_, L2_ で始まる名前は外す

.PARAMETER Only
    流すリポを絞る（l2, c2, v2, ws をカンマ区切りで）。既定は全部。
    絞ったときは、流したリポの既知の失敗だけを比べる。

.PARAMETER RepoRoot
    4 つのリポが並ぶディレクトリ。既定はこのリポの親。

.PARAMETER KnownFailuresPath
    既知の失敗の一覧。既定は scripts/known-failures.json。

.PARAMETER ReportDir
    結果を置くディレクトリ。既定は reports/check-all（git の対象外）。
    report.json の failures を見れば、今回の失敗の ID をそのまま写せる。

.PARAMETER StepTimeoutSec
    1 つのコマンドを待つ上限。

.EXAMPLE
    .\scripts\check-all.ps1

.EXAMPLE
    .\scripts\check-all.ps1 -Only ws
    pwsh のテストだけを流す。

.NOTES
    終了コード: 0 = 既知どおり / 1 = 新しい失敗、解消済みの残り、または流せなかった
#>

param(
    [string[]]$Only = @("l2", "c2", "v2", "ws"),

    [string]$RepoRoot = "",

    [string]$KnownFailuresPath = "",

    [string]$ReportDir = "",

    [int]$StepTimeoutSec = 1800
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

foreach ($lib in @("native", "check-results", "docker")) {
    . (Join-Path $PSScriptRoot "lib/$lib.ps1")
}

# WHY: pwsh -File から渡すとカンマ区切りが 1 つの文字列のまま届くので、ここで分ける。
$Only = @($Only | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
# WHY: 呼び出し元の変数が空のとき、1 つも流さないまま「失敗 0 件」の PASS を返さない。
if ($Only.Count -eq 0) {
    Write-Host "[FAIL] -Only に流すリポがありません (l2, c2, v2, ws から選んでください)" -ForegroundColor Red
    exit 1
}
foreach ($repo in $Only) {
    if ($repo -notin @("l2", "c2", "v2", "ws")) {
        Write-Host "[FAIL] -Only に知らないリポがあります: $repo (l2, c2, v2, ws から選んでください)" -ForegroundColor Red
        exit 1
    }
}

$WsDir = Split-Path -Parent $PSScriptRoot
if (-not $RepoRoot) { $RepoRoot = Split-Path -Parent $WsDir }
if (-not $KnownFailuresPath) { $KnownFailuresPath = Join-Path $PSScriptRoot "known-failures.json" }
if (-not $ReportDir) { $ReportDir = Join-Path $WsDir "reports/check-all" }

$L2Dir = Join-Path $RepoRoot "aibyss-lab-lounge"
$C2Dir = Join-Path $RepoRoot "aibyss-coral-chronicle"
$V2Dir = Join-Path $RepoRoot "aibyss-nautilus-v2"

# WHY: 親シェルの環境は変えず、ここに並べた変更だけを子プロセスへ渡す。
#      REDIS_URL を消さず閉じたポートへ向けるのは、消すと既定の本番ストリームへ届くテストがあるため。
#      DOTENV_CONFIG_PATH は V2 の dotenv/config 用。PYTHON_DOTENV_DISABLED は Node には効かないので、
#      これがないと手元の .env を読み、ここで外した REDIS_STREAM_KEY まで戻してしまう。
$ChildEnvironment = @{
    PYTHON_DOTENV_DISABLED = "1"
    DOTENV_CONFIG_PATH     = (Join-Path $ReportDir "no-such-dotenv")
    REDIS_URL              = "redis://127.0.0.1:6"
    REDIS_STREAM_KEY       = $null
    LANGSMITH_TRACING      = "false"
    LANGSMITH_TRACING_V2   = "false"
    LANGCHAIN_TRACING      = "false"
    LANGCHAIN_TRACING_V2   = "false"
    ANTHROPIC_BASE_URL     = $null
    ANTHROPIC_API_URL      = $null
    ANTHROPIC_AUTH_TOKEN   = $null
    OPENAI_BASE_URL        = $null
    OPENAI_API_BASE        = $null
    GOOGLE_GEMINI_BASE_URL = $null
    # WHY: 調査で立てた PYTEST_ADDOPTS="-k ..." が親に残っていると、一部のテストだけが流れて PASS になる。
    #      NODE_OPTIONS は vitest と tsc の動きを変える。関門の結果を、流したシェルの状態で変えない。
    PYTEST_ADDOPTS         = $null
    PYTEST_PLUGINS         = $null
    NODE_OPTIONS           = $null
    # WHY: 統合テストの宛先は、redis-test を起動できたときだけ Start-RedisTest が入れる。親に残った値は渡さない。
    #      別の Redis を指したまま流すと、テストの CLIENT KILL がその Redis の接続を切る。
    REDIS_TEST_URL            = $null
    AIBYSS_REQUIRE_REDIS_TEST = $null
}

# 統合テストの宛先。docker-compose.yml の redis-test と同じポート。
# WHY: テストは CLIENT KILL や XGROUP DESTROY を流すので、本番の Redis と取り違えない別のポートにしてある。
$RedisTestUrl = "redis://127.0.0.1:16379/0"
# WHY: run スクリプトは .env をプロセスの環境へ読み込むので、同じシェルで流すと C2, V2, L2 の設定が残り、正常なテストが
#      赤くなる（C2_EMBEDDING_MODEL, L2_C2_URL など）。名前は機能の追加で増えるので、列挙せず親の環境を走査して外す。
#      L2 のテストは自分の conftest でも L2_ を外すので、ここで外しても必要なものは失わない。
foreach ($name in @(Get-ChildItem Env: | Where-Object { $_.Name -match '^(C2|V2|L2)_' } | ForEach-Object { $_.Name })) {
    $ChildEnvironment[$name] = $null
}

$Steps = [System.Collections.Generic.List[pscustomobject]]::new()

function Invoke-Step {
    <#
    .SYNOPSIS
        コマンドを子プロセスで流し、出力をログへ残して結果を返す。

    .PARAMETER Repo
        リポの略号。

    .PARAMETER Tool
        失敗の ID に入るツール名。

    .PARAMETER FilePath
        コマンド名。

    .PARAMETER ArgumentList
        引数。

    .PARAMETER WorkingDirectory
        作業ディレクトリ。

    .OUTPUTS
        Invoke-NativeCapture の結果
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Tool,
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [Parameter(Mandatory)][string]$WorkingDirectory
    )

    Write-Host "[$Repo] $FilePath $($ArgumentList -join ' ')" -ForegroundColor Cyan
    $result = Invoke-NativeCapture -FilePath $FilePath -ArgumentList $ArgumentList -WorkingDirectory $WorkingDirectory `
        -Environment $ChildEnvironment -TimeoutSec $StepTimeoutSec
    $logPath = Join-Path $ReportDir "$Repo-$Tool.log"
    "$($result.StdOut)`n$($result.StdErr)" | Set-Content -LiteralPath $logPath -Encoding UTF8
    return $result
}

function Add-StepResult {
    <#
    .SYNOPSIS
        1 ステップの結果を記録し、表示する。

    .PARAMETER Repo
        リポの略号。

    .PARAMETER Tool
        ツール名。

    .PARAMETER FailureIds
        このステップの失敗の ID。

    .PARAMETER TestCount
        集めたテストの件数。skip を含む（数えられないステップは $null）。

    .PARAMETER SkippedCount
        そのうち skip の件数（数えられないステップは $null）。
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Tool,
        [AllowEmptyCollection()][string[]]$FailureIds = @(),
        $TestCount = $null,
        $SkippedCount = $null
    )

    $Steps.Add([pscustomobject]@{ repo = $Repo; tool = $Tool; tests = $TestCount; skipped = $SkippedCount; failures = @($FailureIds) })
    $countText = if ($null -ne $TestCount) { "$TestCount 件中 " } else { "" }
    if ($null -ne $SkippedCount) {
        $countText += "(skip $SkippedCount 件) "
    }
    $color = if ($FailureIds.Count -gt 0) { "Yellow" } else { "Green" }
    Write-Host "      -> ${countText}失敗 $($FailureIds.Count) 件" -ForegroundColor $color
}

function Get-RunProblemId {
    <#
    .SYNOPSIS
        コマンドそのものが流れなかったときの失敗の ID を返す。

    .PARAMETER Result
        Invoke-NativeCapture の結果。

    .PARAMETER Prefix
        ID の先頭（l2::pytest など）。

    .OUTPUTS
        ID。問題なく流れていれば $null
    #>
    param(
        [Parameter(Mandatory)]$Result,
        [Parameter(Mandatory)][string]$Prefix
    )

    if (-not $Result.Started) {
        return "${Prefix}::tool-missing"
    }
    if ($Result.TimedOut) {
        return "${Prefix}::timeout"
    }
    return $null
}

function Invoke-PytestStep {
    <#
    .SYNOPSIS
        pytest を流し、junit XML で判定する。

    .DESCRIPTION
        終了コード 1 はテストの失敗。2 以上は途中で止まった（テストが全部は流れていない）ので、
        結果ファイルに失敗がなくても失敗として数える。
        --continue-on-collection-errors は、import できないファイルが 1 つあっても残りを流すため。

    .PARAMETER Repo
        リポの略号。

    .PARAMETER Dir
        リポの場所。
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Dir
    )

    $junitPath = Join-Path $ReportDir "$Repo-pytest.xml"
    Remove-Item -LiteralPath $junitPath -ErrorAction SilentlyContinue
    $result = Invoke-Step -Repo $Repo -Tool "pytest" -FilePath "uv" -WorkingDirectory $Dir -ArgumentList @(
        "run", "--frozen", "--all-extras", "pytest", "--junitxml=$junitPath", "--continue-on-collection-errors", "-q"
    )

    $prefix = "${Repo}::pytest"
    $problem = Get-RunProblemId -Result $result -Prefix $prefix
    if ($problem) {
        Add-StepResult -Repo $Repo -Tool "pytest" -FailureIds @($problem)
        return
    }
    if (-not (Test-Path -LiteralPath $junitPath)) {
        Add-StepResult -Repo $Repo -Tool "pytest" -FailureIds @("${prefix}::no-report")
        return
    }

    $parsed = Get-PytestFailureId -Path $junitPath -Repo $Repo
    $ids = [System.Collections.Generic.List[string]]::new()
    $ids.AddRange([string[]]$parsed.FailureIds)
    if ($result.ExitCode -ge 2) {
        $ids.Add("${prefix}::exit-$($result.ExitCode)")
    } elseif ($result.ExitCode -eq 1 -and $ids.Count -eq 0) {
        $ids.Add("${prefix}::exit-1-without-failures")
    }
    # WHY: 全件 skip は pytest から見れば成功（exit 0）で、1 件も流れていないのに緑になる。
    if ($parsed.TestCount - $parsed.SkippedCount -le 0) {
        $ids.Add("${prefix}::no-tests")
    }
    Add-StepResult -Repo $Repo -Tool "pytest" -FailureIds $ids.ToArray() -TestCount $parsed.TestCount -SkippedCount $parsed.SkippedCount
}

function Invoke-UvLockStep {
    <#
    .SYNOPSIS
        uv lock --check で、lock が pyproject.toml と揃っているかを確かめる。

    .PARAMETER Repo
        リポの略号。

    .PARAMETER Dir
        リポの場所。
    #>
    param(
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$Dir
    )

    $result = Invoke-Step -Repo $Repo -Tool "uv-lock" -FilePath "uv" -WorkingDirectory $Dir -ArgumentList @("lock", "--check")
    $prefix = "${Repo}::uv-lock"
    $problem = Get-RunProblemId -Result $result -Prefix $prefix
    if ($problem) {
        Add-StepResult -Repo $Repo -Tool "uv-lock" -FailureIds @($problem)
    } elseif ($result.ExitCode -ne 0) {
        Add-StepResult -Repo $Repo -Tool "uv-lock" -FailureIds @("${prefix}::outdated")
    } else {
        Add-StepResult -Repo $Repo -Tool "uv-lock"
    }
}

function Invoke-NodeVersionStep {
    <#
    .SYNOPSIS
        node -v を確かめ、package.json の engines を満たさなければ失敗にする。

    .DESCRIPTION
        WHY: 別の版の Node で流したテストの緑は、配信で動く保証にならない。

    .PARAMETER Dir
        V2 の場所。
    #>
    param([Parameter(Mandatory)][string]$Dir)

    $result = Invoke-Step -Repo "v2" -Tool "node" -FilePath "node" -WorkingDirectory $Dir -ArgumentList @("-v")
    $problem = Get-RunProblemId -Result $result -Prefix "v2::node"
    if ($problem) {
        Add-StepResult -Repo "v2" -Tool "node" -FailureIds @($problem)
        return
    }
    $version = $result.StdOut.Trim()
    if ($result.ExitCode -ne 0 -or -not $version) {
        Add-StepResult -Repo "v2" -Tool "node" -FailureIds @("v2::node::unreadable")
        return
    }

    $package = Get-Content -LiteralPath (Join-Path $Dir "package.json") -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
    $range = if ($package.ContainsKey("engines") -and $package["engines"].ContainsKey("node")) { $package["engines"]["node"] } else { $null }
    if (-not $range) {
        Write-Host "      node $version (package.json に engines.node なし)" -ForegroundColor Gray
        Add-StepResult -Repo "v2" -Tool "node"
        return
    }

    $satisfied = Test-NodeEngineRange -Version $version -Range $range
    if ($null -eq $satisfied) {
        Add-StepResult -Repo "v2" -Tool "node" -FailureIds @("v2::node::engines-unreadable")
    } elseif (-not $satisfied) {
        Write-Host "      node $version は engines ($range) を満たしません" -ForegroundColor Red
        Add-StepResult -Repo "v2" -Tool "node" -FailureIds @("v2::node::engines")
    } else {
        Write-Host "      node $version は engines ($range) を満たします" -ForegroundColor Gray
        Add-StepResult -Repo "v2" -Tool "node"
    }
}

function Invoke-TypecheckStep {
    <#
    .SYNOPSIS
        pnpm typecheck を流し、型エラーの ID を集める。

    .PARAMETER Dir
        V2 の場所。
    #>
    param([Parameter(Mandatory)][string]$Dir)

    $result = Invoke-Step -Repo "v2" -Tool "typecheck" -FilePath "pnpm" -WorkingDirectory $Dir -ArgumentList @("typecheck", "--pretty", "false")
    $problem = Get-RunProblemId -Result $result -Prefix "v2::typecheck"
    if ($problem) {
        Add-StepResult -Repo "v2" -Tool "typecheck" -FailureIds @($problem)
        return
    }
    $ids = @(Get-TscFailureId -Text $result.StdOut -Repo "v2")
    if ($result.ExitCode -ne 0 -and $ids.Count -eq 0) {
        # 書式に合う行がないのに失敗している。読めないものを緑にしない。
        $ids = @("v2::typecheck::exit-$($result.ExitCode)")
    }
    Add-StepResult -Repo "v2" -Tool "typecheck" -FailureIds $ids
}

function Invoke-VitestStep {
    <#
    .SYNOPSIS
        pnpm test を流し、json レポートで判定する。

    .PARAMETER Dir
        V2 の場所。
    #>
    param([Parameter(Mandatory)][string]$Dir)

    $jsonPath = Join-Path $ReportDir "v2-vitest.json"
    Remove-Item -LiteralPath $jsonPath -ErrorAction SilentlyContinue
    # WHY: pnpm は引数をシェル用に引用し直すので、バックスラッシュのパスだと二重になって届くことがある。
    $result = Invoke-Step -Repo "v2" -Tool "vitest" -FilePath "pnpm" -WorkingDirectory $Dir -ArgumentList @("test", "--reporter=json", "--outputFile=$($jsonPath -replace '\\', '/')")
    $problem = Get-RunProblemId -Result $result -Prefix "v2::vitest"
    if ($problem) {
        Add-StepResult -Repo "v2" -Tool "vitest" -FailureIds @($problem)
        return
    }
    if (-not (Test-Path -LiteralPath $jsonPath)) {
        Add-StepResult -Repo "v2" -Tool "vitest" -FailureIds @("v2::vitest::no-report")
        return
    }

    $parsed = Get-VitestFailureId -Path $jsonPath -Repo "v2" -RootDir $Dir
    $ids = [System.Collections.Generic.List[string]]::new()
    $ids.AddRange([string[]]$parsed.FailureIds)
    if ($result.ExitCode -ne 0 -and $ids.Count -eq 0) {
        $ids.Add("v2::vitest::exit-$($result.ExitCode)")
    }
    # WHY: 全件 skip は vitest から見れば成功（exit 0）で、1 件も流れていないのに緑になる。
    if ($parsed.TestCount - $parsed.SkippedCount -le 0) {
        $ids.Add("v2::vitest::no-tests")
    }
    Add-StepResult -Repo "v2" -Tool "vitest" -FailureIds $ids.ToArray() -TestCount $parsed.TestCount -SkippedCount $parsed.SkippedCount
}

function Invoke-WsTestStep {
    <#
    .SYNOPSIS
        scripts/tests/run-all.ps1 を流し、結果 json で判定する。
    #>
    $jsonPath = Join-Path $ReportDir "ws-pwsh.json"
    Remove-Item -LiteralPath $jsonPath -ErrorAction SilentlyContinue
    $runner = Join-Path $PSScriptRoot "tests/run-all.ps1"
    $result = Invoke-Step -Repo "ws" -Tool "pwsh" -FilePath "pwsh" -WorkingDirectory $WsDir -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $runner, "-ResultPath", $jsonPath
    )
    $problem = Get-RunProblemId -Result $result -Prefix "ws::pwsh"
    if ($problem) {
        Add-StepResult -Repo "ws" -Tool "pwsh" -FailureIds @($problem)
        return
    }
    if (-not (Test-Path -LiteralPath $jsonPath)) {
        Add-StepResult -Repo "ws" -Tool "pwsh" -FailureIds @("ws::pwsh::no-report")
        return
    }

    $parsed = Get-WsTestFailureId -Path $jsonPath
    $ids = [System.Collections.Generic.List[string]]::new()
    $ids.AddRange([string[]]$parsed.FailureIds)
    if ($result.ExitCode -ne 0 -and $ids.Count -eq 0) {
        $ids.Add("ws::pwsh::exit-$($result.ExitCode)")
    }
    Add-StepResult -Repo "ws" -Tool "pwsh" -FailureIds $ids.ToArray() -TestCount $parsed.TestCount
}

function Start-RedisTest {
    <#
    .SYNOPSIS
        C2 と V2 の統合テストのため、compose の redis-test を起動する。

    .DESCRIPTION
        起動できたら、子プロセスへ REDIS_TEST_URL と AIBYSS_REQUIRE_REDIS_TEST=1 を渡す。
        起動できなければ ws::redis-test::not-run を失敗として数える。
        WHY: Docker がないと統合テストは skip になり、Redis の再接続や PEL の回収を確かめないまま緑になる。

    .OUTPUTS
        bool（compose up まで進んだか。片付けが要るかの判定に使う）
    #>
    Write-Host "[ws] docker compose --profile test up -d --wait redis-test" -ForegroundColor Cyan
    $docker = Test-DockerDaemon
    if (-not $docker.Ok) {
        Write-Host "      $($docker.Reason)。C2 と V2 の統合テストは流れません" -ForegroundColor Yellow
        Add-StepResult -Repo "ws" -Tool "redis-test" -FailureIds @("ws::redis-test::not-run")
        return $false
    }

    # WHY: compose up の最中に Ctrl+C などで止められても finally が片付けるよう、呼ぶ前に印を立てる
    #      （止められると、呼び出し側の戻り値の代入まで届かない）。Docker がないときは up まで進まないので立てない。
    $script:redisTestTouched = $true
    # WHY: 名前を挙げたものだけを起動する。profile を付けた redis-test は、名前を挙げないと起動しない。
    $result = Invoke-NativeCapture -FilePath "docker" -WorkingDirectory $WsDir -TimeoutSec 120 -ArgumentList @(
        "compose", "--profile", "test", "up", "-d", "--wait", "--wait-timeout", "60", "redis-test"
    )
    "$($result.StdOut)`n$($result.StdErr)" | Set-Content -LiteralPath (Join-Path $ReportDir "ws-redis-test.log") -Encoding UTF8
    if (-not $result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) {
        Write-Host "      redis-test を起動できません (ws-redis-test.log)。C2 と V2 の統合テストは流れません" -ForegroundColor Yellow
        Add-StepResult -Repo "ws" -Tool "redis-test" -FailureIds @("ws::redis-test::not-run")
        return $true
    }

    $ChildEnvironment["REDIS_TEST_URL"] = $RedisTestUrl
    $ChildEnvironment["AIBYSS_REQUIRE_REDIS_TEST"] = "1"
    Add-StepResult -Repo "ws" -Tool "redis-test"
    return $true
}

function Stop-RedisTest {
    <#
    .SYNOPSIS
        redis-test を止めて消す。

    .DESCRIPTION
        名前を挙げた redis-test だけを止めて消す（rm -sf）。同じ compose の本番の redis には触らない。
        データは tmpfs にあるので、消せば残らない。消せなくても関門の判定は変えず、黄色で知らせる
        （残っても loopback だけで待ち受け、次の回はテストが最初に中身を消す）。
    #>
    $result = Invoke-NativeCapture -FilePath "docker" -WorkingDirectory $WsDir -TimeoutSec 60 -ArgumentList @(
        "compose", "--profile", "test", "rm", "-sf", "redis-test"
    )
    if (-not $result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) {
        Write-Host "[ws] redis-test を片付けられませんでした。docker compose --profile test rm -sf redis-test で消せます" -ForegroundColor Yellow
    }
}

# ─── 流す ───────────────────────────────────────────────────────

New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null

try {
    $Known = Read-KnownFailureId -Path $KnownFailuresPath
} catch {
    Write-Host "[FAIL] 既知の失敗の一覧を読めません ($KnownFailuresPath): $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}

# WHY: 統合テストがあるのは C2 と V2 だけ。L2 と WS だけを流すときは Docker に触らない。
$needsRedisTest = @($Only | Where-Object { $_ -in @("c2", "v2") }).Count -gt 0
$redisTestTouched = $false
try {
    if ($needsRedisTest) {
        $redisTestTouched = Start-RedisTest
    }
    if ("l2" -in $Only) {
        Invoke-PytestStep -Repo "l2" -Dir $L2Dir
        Invoke-UvLockStep -Repo "l2" -Dir $L2Dir
    }
    if ("c2" -in $Only) {
        # C2 は pytest が dev extra にあるので、--frozen だけでは流せない。
        Invoke-PytestStep -Repo "c2" -Dir $C2Dir
        Invoke-UvLockStep -Repo "c2" -Dir $C2Dir
    }
    if ("v2" -in $Only) {
        Invoke-NodeVersionStep -Dir $V2Dir
        Invoke-TypecheckStep -Dir $V2Dir
        Invoke-VitestStep -Dir $V2Dir
    }
    if ("ws" -in $Only) {
        Invoke-WsTestStep
    }
} finally {
    # WHY: 途中で止められても、起動しかけたものも含めて片付ける。
    if ($redisTestTouched) {
        Stop-RedisTest
    }
}

# ─── 既知の失敗と比べる ─────────────────────────────────────────

$actual = @($Steps | ForEach-Object { $_.failures } | Where-Object { $_ })
$knownForRun = @($Only | ForEach-Object { $Known[$_] } | Where-Object { $_ })
$comparison = Compare-FailureSet -Actual $actual -Known $knownForRun

$report = [ordered]@{
    ok       = ($comparison.New.Count -eq 0 -and $comparison.Resolved.Count -eq 0)
    only     = @($Only)
    new      = @($comparison.New)
    resolved = @($comparison.Resolved)
    expected = @($comparison.Expected)
    failures = @($actual | Sort-Object -Unique)
    steps    = @($Steps)
}
$report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $ReportDir "report.json") -Encoding UTF8

Write-Host ""
Write-Host "既知どおりの失敗: $($comparison.Expected.Count) 件" -ForegroundColor Gray
foreach ($id in $comparison.New) {
    Write-Host "[NEW]      $id" -ForegroundColor Red
}
foreach ($id in $comparison.Resolved) {
    Write-Host "[RESOLVED] $id  (直っているので known-failures.json から消してください)" -ForegroundColor Red
}
Write-Host "結果: $(Join-Path $ReportDir 'report.json')" -ForegroundColor Gray

if ($report.ok) {
    Write-Host "PASS" -ForegroundColor Green
    exit 0
}
Write-Host "FAIL" -ForegroundColor Red
exit 1
