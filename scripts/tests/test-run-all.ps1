# run-all.ps1 の失敗の判定のテスト。写しの横に小さな test-*.ps1 を植えて流すので、本物のテストは流さない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")

$script:RunAll = Join-Path $script:TestsDir "run-all.ps1"

function Get-PlantedBody {
    <#
    .SYNOPSIS
        結果の json を書いて終わる、植えるテストの本文を作る。

    .PARAMETER Total
        結果の total。

    .PARAMETER Failed
        結果の failed。

    .PARAMETER ExitCode
        終了コード。

    .OUTPUTS
        string
    #>
    param([int]$Total = 2, [string[]]$Failed = @(), [int]$ExitCode = 0)
    $json = @{ total = $Total; failed = @($Failed) } | ConvertTo-Json -Compress
    return "param([string]`$ResultPath)`n'$json' | Set-Content -LiteralPath `$ResultPath -Encoding UTF8`nexit $ExitCode"
}

function Invoke-PlantedRunAll {
    <#
    .SYNOPSIS
        run-all.ps1 の写しの横にテストを植えて流す。

    .PARAMETER Files
        植えるファイルの名前と本文。

    .PARAMETER Arguments
        run-all.ps1 への追加の引数。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Result）。Result は run-all.ps1 が書いた結果 json
    #>
    param([hashtable]$Files = @{}, [string[]]$Arguments = @())

    $sandbox = New-TestSandbox
    Copy-Item -LiteralPath $script:RunAll -Destination $sandbox
    foreach ($name in $Files.Keys) {
        Set-Content -LiteralPath (Join-Path $sandbox $name) -Value $Files[$name] -Encoding UTF8
    }
    $resultPath = Join-Path $sandbox "result.json"
    $run = Invoke-ChildScript -ScriptPath (Join-Path $sandbox "run-all.ps1") -Arguments (@("-ResultPath", $resultPath) + $Arguments)
    $result = if (Test-Path -LiteralPath $resultPath) { Get-Content -LiteralPath $resultPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
    return [pscustomobject]@{ ExitCode = $run.ExitCode; Text = "$($run.StdOut)`n$($run.StdErr)"; Result = $result }
}

Invoke-TestCase "good-files-are-added-up" {
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody -Total 2); "test-b.ps1" = (Get-PlantedBody -Total 3) }
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Equal 5 $run.Result.total
    Assert-Equal 0 @($run.Result.failed).Count
}

Invoke-TestCase "failed-cases-are-named-by-file" {
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody -Total 2 -Failed @("case-1") -ExitCode 1) }
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "test-a::case-1" @($run.Result.failed)[0]
}

Invoke-TestCase "file-that-crashes-is-a-failure" {
    # 良いファイルと並んでいても、結果を残さずに落ちたものを緑にしない。
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody); "test-b.ps1" = "throw 'boom'" }
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "test-b::crashed-exit-1" @($run.Result.failed)[0]
}

Invoke-TestCase "file-with-a-syntax-error-is-a-failure" {
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody); "test-b.ps1" = "if (" }
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "test-b::crashed-exit-1" @($run.Result.failed)[0]
}

Invoke-TestCase "no-test-files-is-a-failure" {
    $run = Invoke-PlantedRunAll
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal 0 $run.Result.total
    Assert-Equal "no-tests" @($run.Result.failed)[0]
}

Invoke-TestCase "filter-that-matches-nothing-is-a-failure" {
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody) } -Arguments @("-Filter", "test-typo*")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "no-tests" @($run.Result.failed)[0]
}

Invoke-TestCase "total-zero-is-a-failure" {
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody -Total 0) }
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "no-tests" @($run.Result.failed)[0]
}

Invoke-TestCase "exit-code-that-disagrees-with-the-result-is-a-failure" {
    # 結果は全部成功と言っていても、終了コードが 0 でなければ途中で何かが起きている。
    $run = Invoke-PlantedRunAll -Files @{ "test-a.ps1" = (Get-PlantedBody -ExitCode 3) }
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Equal "test-a::exit-3" @($run.Result.failed)[0]
}

Complete-TestFile -ResultPath $ResultPath
