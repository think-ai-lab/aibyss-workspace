# aibyss.ps1 のテスト。写しの横に偽の start-services.ps1 と stop-services.ps1 を置いて流すので、実サービスに触らない。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")

function New-AibyssCopy {
    <#
    .SYNOPSIS
        aibyss.ps1 の写しと、偽の start-services.ps1 と stop-services.ps1 を一時ディレクトリに置く。

    .PARAMETER ExitCode
        偽のスクリプトの終了コード。

    .OUTPUTS
        PSCustomObject（Script, ArgsPath）
    #>
    param([int]$ExitCode)
    $sandbox = New-TestSandbox
    $copyPath = Join-Path $sandbox "aibyss.ps1"
    Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "aibyss.ps1") -Destination $copyPath
    $argsPath = Join-Path $sandbox "received.txt"
    $stub = @"
param([string]`$Mode, [switch]`$NoVoicevox, [switch]`$Irodori, [switch]`$DryRun)
"Mode=`$Mode NoVoicevox=`$NoVoicevox Irodori=`$Irodori DryRun=`$DryRun" | Set-Content -LiteralPath '$argsPath' -Encoding UTF8
exit $ExitCode
"@
    Set-Content -LiteralPath (Join-Path $sandbox "start-services.ps1") -Value $stub -Encoding UTF8
    $stopStub = @"
param([switch]`$StopRedis)
"StopRedis=`$StopRedis" | Set-Content -LiteralPath '$argsPath' -Encoding UTF8
exit $ExitCode
"@
    Set-Content -LiteralPath (Join-Path $sandbox "stop-services.ps1") -Value $stopStub -Encoding UTF8
    return [pscustomobject]@{ Script = $copyPath; ArgsPath = $argsPath }
}

Invoke-TestCase "start-failure-is-propagated" {
    $copy = New-AibyssCopy -ExitCode 1
    Assert-Equal 1 (Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("start", "dev")).ExitCode
}

Invoke-TestCase "start-exit-code-is-passed-as-is" {
    $copy = New-AibyssCopy -ExitCode 7
    Assert-Equal 7 (Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("start")).ExitCode
}

Invoke-TestCase "start-success-is-0" {
    $copy = New-AibyssCopy -ExitCode 0
    Assert-Equal 0 (Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("start")).ExitCode
}

Invoke-TestCase "start-passes-the-options" {
    $copy = New-AibyssCopy -ExitCode 0
    [void](Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("start", "prod", "-NoVoicevox", "-Irodori", "-DryRun"))
    $received = Get-Content -LiteralPath $copy.ArgsPath -Raw
    Assert-Match $received 'Mode=prod'
    Assert-Match $received 'NoVoicevox=True'
    Assert-Match $received 'Irodori=True'
    Assert-Match $received 'DryRun=True'
}

Invoke-TestCase "start-defaults-to-dev-without-dry-run" {
    $copy = New-AibyssCopy -ExitCode 0
    [void](Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("start"))
    $received = Get-Content -LiteralPath $copy.ArgsPath -Raw
    Assert-Match $received 'Mode=dev'
    Assert-Match $received 'DryRun=False'
}

Invoke-TestCase "stop-failure-is-propagated" {
    $copy = New-AibyssCopy -ExitCode 1
    Assert-Equal 1 (Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("stop")).ExitCode
}

Invoke-TestCase "stop-success-is-0" {
    $copy = New-AibyssCopy -ExitCode 0
    Assert-Equal 0 (Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("stop")).ExitCode
}

Invoke-TestCase "stop-passes-the-option" {
    $copy = New-AibyssCopy -ExitCode 0
    [void](Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("stop", "-StopRedis"))
    Assert-Match (Get-Content -LiteralPath $copy.ArgsPath -Raw) 'StopRedis=True'
    [void](Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("stop"))
    Assert-Match (Get-Content -LiteralPath $copy.ArgsPath -Raw) 'StopRedis=False'
}

Invoke-TestCase "no-arguments-shows-help-and-exits-0" {
    $copy = New-AibyssCopy -ExitCode 9
    $result = Invoke-ChildScript -ScriptPath $copy.Script
    Assert-Equal 0 $result.ExitCode
    Assert-Match $result.StdOut 'start'
    Assert-False (Test-Path -LiteralPath $copy.ArgsPath) "ヘルプでは起動しない"
}

Invoke-TestCase "detailed-shows-the-comment-based-help" {
    # #Requires の行のすぐ下にヘルプのコメントを置くと、PowerShell は 2 つを 1 つのコメントとして読み、ヘルプを捨てる。
    $copy = New-AibyssCopy -ExitCode 9
    $result = Invoke-ChildScript -ScriptPath $copy.Script -Arguments @("-Detailed")
    Assert-Equal 0 $result.ExitCode $result.StdOut
    Assert-Match $result.StdOut 'オーケストレーターファサード'
    Assert-Match $result.StdOut 'L2 は stop では止まらない'
    Assert-False (Test-Path -LiteralPath $copy.ArgsPath) "ヘルプでは起動しない"
}

Complete-TestFile -ResultPath $ResultPath
