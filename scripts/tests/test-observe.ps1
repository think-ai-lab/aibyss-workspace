# 配信の振り返り（observe.py と、その包みのスクリプト）のテスト。LangSmith にも C2 にも触らない。
# observe.py の中身は test_observe.py（Python の unittest）で、終了コードの受け渡しは偽の uv で確かめる。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")

# observe.py は L2 の環境を借りて動くので、テストも L2 の .venv の Python で流す。
$script:L2Python = Join-Path (Split-Path -Parent (Split-Path -Parent $script:ScriptsDir)) "aibyss-lab-lounge/.venv/Scripts/python.exe"

function New-ObserveCopy {
    <#
    .SYNOPSIS
        aibyss.ps1 と observe.ps1 の写しを、隣に偽の L2 がある一時ディレクトリに置く。

    .DESCRIPTION
        observe.py は空のファイルで代用する（実行するのは偽の uv なので、中身は読まれない）。

    .PARAMETER UvExitCode
        偽の uv（observe.py の実行の代わり）の終了コード。

    .OUTPUTS
        PSCustomObject（Aibyss, Observe, Scenario, Environment）
    #>
    param([int]$UvExitCode)
    $sandbox = New-TestSandbox
    $scripts = Join-Path $sandbox "aibyss-workspace/scripts"
    New-Item -ItemType Directory -Force -Path $scripts, (Join-Path $sandbox "aibyss-lab-lounge") | Out-Null
    foreach ($name in @("aibyss.ps1", "observe.ps1")) {
        Copy-Item -LiteralPath (Join-Path $script:ScriptsDir $name) -Destination $scripts
    }
    Set-Content -LiteralPath (Join-Path $scripts "observe.py") -Value "" -Encoding UTF8
    $scenario = New-FakeToolScenario -Directory $sandbox -Rules @{ uv = @(@{ match = "^run --extra obs python "; exit = $UvExitCode }) }
    return [pscustomobject]@{
        Aibyss      = Join-Path $scripts "aibyss.ps1"
        Observe     = Join-Path $scripts "observe.ps1"
        Scenario    = $scenario
        Environment = Get-FakeToolEnvironment -Scenario $scenario
    }
}

Invoke-TestCase "observe-ps1-returns-the-exit-code-of-observe-py" {
    foreach ($code in @(0, 1, 7)) {
        $copy = New-ObserveCopy -UvExitCode $code
        $result = Invoke-ChildScript -ScriptPath $copy.Observe -Environment $copy.Environment
        Assert-Equal $code $result.ExitCode "$($result.StdOut)$($result.StdErr)"
        Assert-Equal 1 @(Read-FakeToolCalls -Scenario $copy.Scenario -Tool "uv").Count
    }
}

Invoke-TestCase "aibyss-observe-returns-the-exit-code-of-observe-py" {
    foreach ($code in @(0, 1, 7)) {
        $copy = New-ObserveCopy -UvExitCode $code
        $result = Invoke-ChildScript -ScriptPath $copy.Aibyss -Arguments @("observe", "prod", "-Since", "2h") -Environment $copy.Environment
        Assert-Equal $code $result.ExitCode "$($result.StdOut)$($result.StdErr)"
        $calls = @(Read-FakeToolCalls -Scenario $copy.Scenario -Tool "uv")
        Assert-Equal 1 $calls.Count
        Assert-Match $calls[0].joined 'observe\.py --mode prod --since 2h'
    }
}

if (Test-Path -LiteralPath $script:L2Python) {
    Invoke-TestCase "observe-py-unit-tests" {
        # -B: テストのたびに scripts の下へ __pycache__ を残さない。
        $result = Invoke-NativeCapture -FilePath $script:L2Python -ArgumentList @("-X", "utf8", "-B", (Join-Path $PSScriptRoot "test_observe.py")) -TimeoutSec 120
        Assert-Equal 0 $result.ExitCode "$($result.StdOut)`n$($result.StdErr)"
        # 1 件も流れないまま緑にしない。件数とスキップは画面にも出す。
        Assert-Match $result.StdErr '(?m)^Ran [1-9]\d* tests'
        Write-Host "         $((@($result.StdErr -split '\r?\n' | Where-Object { $_ -match '^(Ran |OK)' })) -join ' / ')" -ForegroundColor Gray
    }
} else {
    Write-Host "  [SKIP] L2 の .venv が無いので、test_observe.py は流していません ($script:L2Python)" -ForegroundColor Yellow
}

Complete-TestFile -ResultPath $ResultPath
