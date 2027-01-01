# テストの土台（_harness.ps1）のテスト。子プロセスの動かし方と、偽のサーバの振る舞いを確かめる。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")

function New-ChildProbe {
    <#
    .SYNOPSIS
        子として流す小さなスクリプトを一時ディレクトリに置く。

    .PARAMETER Body
        スクリプトの本文。

    .OUTPUTS
        string（スクリプトのパス）
    #>
    param([Parameter(Mandatory)][string]$Body)
    $path = Join-Path (New-TestSandbox) "child-probe.ps1"
    Set-Content -LiteralPath $path -Value $Body -Encoding UTF8
    return $path
}

$script:EncodingProbe = @'
Write-Host "cp=$([Console]::OutputEncoding.CodePage)"
Write-Host "標準出力の日本語"
[Console]::Error.WriteLine("標準エラーの日本語")
'@

Invoke-TestCase "child-console-is-utf8-and-japanese-reads-back" {
    # 子の console が機械の既定のコードページのままだと、日本語を表せない Windows では ? に潰れ、出力の比較が全部落ちる。
    $result = Invoke-ChildScript -ScriptPath (New-ChildProbe -Body $script:EncodingProbe)
    Assert-Equal 0 $result.ExitCode "$($result.StdOut)`n$($result.StdErr)"
    Assert-Match $result.StdOut 'cp=65001'
    Assert-Match $result.StdOut '標準出力の日本語'
    Assert-Match $result.StdErr '標準エラーの日本語'
}

Invoke-TestCase "child-console-is-utf8-without-system32-on-the-path" {
    # PATH を空にするテストがあるので、chcp は PATH に頼らず探す。
    $result = Invoke-ChildScript -ScriptPath (New-ChildProbe -Body $script:EncodingProbe) -Environment @{ PATH = (New-TestSandbox) }
    Assert-Equal 0 $result.ExitCode "$($result.StdOut)`n$($result.StdErr)"
    Assert-Match $result.StdOut 'cp=65001'
    Assert-Match $result.StdOut '標準出力の日本語'
}

Invoke-TestCase "child-arguments-arrive-unchanged" {
    # cmd を通るので、cmd が特別に読む文字でも割れたり消えたりしないことを確かめる。
    $sandbox = New-TestSandbox
    $received = Join-Path $sandbox "received.json"
    $probe = New-ChildProbe -Body "@(`$args) | ConvertTo-Json -AsArray | Set-Content -LiteralPath '$received' -Encoding UTF8"
    $values = @(
        "plain", "a b", "a  b", "it's", "a&b", "a|b", "a^b", "a<b>c", "(x)", "100%", "%PATH%", "a!b", "!PATH!", "",
        "tail\", "a b\", "x`"y", "`"quoted`"", "a\`"b", "a\\b", "l2,c2,v2", "a=b", "a;b", "日本語"
    )
    $result = Invoke-ChildScript -ScriptPath $probe -Arguments $values
    Assert-Equal 0 $result.ExitCode "$($result.StdOut)`n$($result.StdErr)"
    $actual = @(Get-Content -LiteralPath $received -Raw -Encoding UTF8 | ConvertFrom-Json)
    Assert-Equal $values.Count $actual.Count ($actual -join " | ")
    for ($i = 0; $i -lt $values.Count; $i++) {
        Assert-True ($values[$i] -ceq $actual[$i]) "[$($values[$i])] が [$($actual[$i])] になりました"
    }
}

Invoke-TestCase "child-script-path-with-special-characters-runs" {
    $directory = Join-Path (New-TestSandbox) "a b&c'd"
    New-Item -ItemType Directory -Force -Path $directory | Out-Null
    $probe = Join-Path $directory "child-probe.ps1"
    Set-Content -LiteralPath $probe -Value "exit 7" -Encoding UTF8
    Assert-Equal 7 (Invoke-ChildScript -ScriptPath $probe).ExitCode
}

Invoke-TestCase "child-exit-code-is-passed-as-is" {
    foreach ($code in @(0, 1, 2, 97)) {
        Assert-Equal $code (Invoke-ChildScript -ScriptPath (New-ChildProbe -Body "exit $code")).ExitCode
    }
}

Invoke-TestCase "child-environment-does-not-change-the-callers-table" {
    $environment = @{ AIBYSS_TEST_SET = "child"; AIBYSS_TEST_REMOVED = $null }
    $env:AIBYSS_TEST_REMOVED = "parent"
    try {
        $result = Invoke-ChildScript -ScriptPath (New-ChildProbe -Body 'Write-Host "set=$env:AIBYSS_TEST_SET removed=[$($null -eq $env:AIBYSS_TEST_REMOVED)]"') -Environment $environment
        Assert-Match $result.StdOut 'set=child'
        Assert-Match $result.StdOut 'removed=\[True\]'
        Assert-Equal 2 $environment.Count "呼び出し元の表は変えない"
    } finally {
        $env:AIBYSS_TEST_REMOVED = $null
    }
}

Invoke-TestCase "child-timeout-stops-the-whole-tree" {
    # cmd の下の pwsh まで止める。cmd だけを止めると、窓のない pwsh が残る。
    $pidPath = Join-Path (New-TestSandbox) "child.pid"
    $probe = New-ChildProbe -Body "`$PID | Set-Content -LiteralPath '$pidPath'`nStart-Sleep -Seconds 60"
    $result = Invoke-ChildScript -ScriptPath $probe -TimeoutSec 8
    Assert-True $result.TimedOut
    Assert-Equal $null $result.ExitCode
    Assert-True (Test-Path -LiteralPath $pidPath) "子が起動していない"
    $childPid = [int](Get-Content -LiteralPath $pidPath -Raw).Trim()
    Assert-True (Wait-ProcessExit -ProcessId $childPid) "pwsh が残っている"
}

Invoke-TestCase "fake-server-bodies-advance-per-call" {
    $route = @{ Status = 200; Bodies = @('{"n":1}', '{"n":2}') }
    $server = Start-FakeHttpServer -Routes @{ "/x" = $route }
    $answers = @(1..3 | ForEach-Object { (Invoke-RestMethod -Uri "$($server.Url)/x" -NoProxy).n })
    Assert-Equal "1 2 2" ($answers -join " ") "最後の本文を返し続ける"
    Assert-Equal 3 $route["Calls"]
}

Invoke-TestCase "free-ports-stay-out-of-the-range-the-os-hands-out" {
    # OS が配る範囲（既定で 49152 以降）の番号は、偽のサーバが開く前に、ほかのプログラムの接続に取られることがある。
    $ports = @(1..60 | ForEach-Object { Get-FreeTcpPort })
    Assert-Equal 60 @($ports | Sort-Object -Unique).Count "同じ番号を 2 回返さない"
    Assert-Equal 0 @($ports | Where-Object { $_ -lt 40000 -or $_ -gt 46999 }).Count ($ports -join " ")
}

Invoke-TestCase "free-port-skips-the-ones-in-use" {
    # 次に返すはずの番号を、偽の HTTP サーバと TCP のリスナーで先に使っておく。
    $next = Get-FreeTcpPort
    $server = Start-FakeHttpServer -Routes @{} -Port $next
    $null = Start-FakeTcpListener -Port (Get-FreeTcpPort) -Address "127.0.0.2"
    $used = $script:NextTestPort
    $script:NextTestPort = $next
    $port = Get-FreeTcpPort
    Assert-Equal $used $port "使用中の $($server.Port) とその次を飛ばす"
}

Complete-TestFile -ResultPath $ResultPath
