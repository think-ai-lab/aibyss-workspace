# 外部コマンドの受け取りと、docker の出力の読み取りのテスト。docker は PATH の先頭の偽物が受ける。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
. (Join-Path $script:ScriptsDir "lib/docker.ps1")

function Use-FakeDocker {
    <#
    .SYNOPSIS
        このプロセスの docker を偽物へ向ける。

    .PARAMETER Rules
        docker の振る舞い。

    .OUTPUTS
        New-FakeToolScenario の結果
    #>
    param([hashtable[]]$Rules)
    $scenario = New-FakeToolScenario -Directory (New-TestSandbox) -Rules @{ docker = $Rules }
    $env:FAKE_TOOL_SCENARIO = $scenario.ScenarioPath
    return $scenario
}

$realPath = $env:PATH
$env:PATH = "$script:FakeToolsDir;$realPath"

# ─── Invoke-NativeCapture ─────────────────────────────────────

$pwshPath = (Get-Process -Id $PID).Path

Invoke-TestCase "capture-returns-exit-code-and-both-streams" {
    $result = Invoke-NativeCapture -FilePath $pwshPath -ArgumentList @("-NoProfile", "-NonInteractive", "-Command", "[Console]::Out.Write('to-out'); [Console]::Error.Write('to-err'); exit 3")
    Assert-True $result.Started
    Assert-False $result.TimedOut
    Assert-Equal 3 $result.ExitCode
    Assert-Equal "to-out" $result.StdOut
    Assert-Equal "to-err" $result.StdErr
}

Invoke-TestCase "capture-missing-command-is-not-started" {
    $result = Invoke-NativeCapture -FilePath "aibyss-no-such-command"
    Assert-False $result.Started
    Assert-Equal $null $result.ExitCode
}

Invoke-TestCase "capture-stops-a-hung-command" {
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    $result = Invoke-NativeCapture -FilePath $pwshPath -ArgumentList @("-NoProfile", "-NonInteractive", "-Command", "Start-Sleep -Seconds 60") -TimeoutSec 1
    Assert-True $result.TimedOut
    Assert-Equal $null $result.ExitCode
    Assert-True ($watch.Elapsed.TotalSeconds -lt 30) "上限で止める"
}

Invoke-TestCase "capture-can-be-stopped-and-stops-the-child" {
    # Ctrl+C と同じ PowerShell の停止の経路で、上限（ここでは 1800 秒）を待たずに戻り、窓のない子を残さない。
    $pidPath = Join-Path (New-TestSandbox) "child.pid"
    $code = "`$PID | Set-Content -LiteralPath '$pidPath'; Start-Sleep -Seconds 30"
    $runner = [powershell]::Create()
    [void]$runner.AddScript({
        param($NativePath, $Pwsh, $Code)
        . $NativePath
        $null = Invoke-NativeCapture -FilePath $Pwsh -ArgumentList @("-NoProfile", "-NonInteractive", "-Command", $Code) -TimeoutSec 1800
    }).AddArgument((Join-Path $script:ScriptsDir "lib/native.ps1")).AddArgument($pwshPath).AddArgument($code)

    $childPid = $null
    $childGone = $false
    try {
        $handle = $runner.BeginInvoke()
        $deadline = (Get-Date).AddSeconds(20)
        while (-not $childPid -and (Get-Date) -lt $deadline) {
            Start-Sleep -Milliseconds 100
            $text = Get-Content -LiteralPath $pidPath -Raw -ErrorAction SilentlyContinue
            if ($text) {
                $childPid = [int]$text.Trim()
            }
        }
        Assert-True $childPid "子が起動しない (完了: $($handle.IsCompleted))"

        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $runner.Stop()
        Assert-True ($watch.Elapsed.TotalSeconds -lt 10) "止まるまで $($watch.Elapsed.TotalSeconds) 秒かかった"
        $childGone = Wait-ProcessExit -ProcessId $childPid
        Assert-True $childGone "子が残っている"
    } finally {
        $runner.Dispose()
        # テストが失敗しても、自分で起動した子を残さない。
        if ($childPid -and -not $childGone) {
            Stop-Process -Id $childPid -Force -ErrorAction SilentlyContinue
        }
    }
}

Invoke-TestCase "capture-environment-reaches-only-the-child" {
    $env:AIBYSS_TEST_REMOVED = "parent"
    $env:AIBYSS_TEST_KEPT = "parent"
    try {
        $code = '"set=$env:AIBYSS_TEST_SET|empty=[$([Environment]::GetEnvironmentVariable(''AIBYSS_TEST_EMPTY'') -eq '''')]|removed=[$($null -eq $env:AIBYSS_TEST_REMOVED)]|kept=$env:AIBYSS_TEST_KEPT" | Write-Output'
        $result = Invoke-NativeCapture -FilePath $pwshPath -ArgumentList @("-NoProfile", "-NonInteractive", "-Command", $code) `
            -Environment @{ AIBYSS_TEST_SET = "child"; AIBYSS_TEST_EMPTY = ""; AIBYSS_TEST_REMOVED = $null }
        Assert-Match $result.StdOut 'set=child'
        Assert-Match $result.StdOut 'empty=\[True\]'
        Assert-Match $result.StdOut 'removed=\[True\]'
        Assert-Match $result.StdOut 'kept=parent'
        Assert-Equal "parent" $env:AIBYSS_TEST_REMOVED "親の環境は変わらない"
        Assert-Equal $null $env:AIBYSS_TEST_SET "親の環境は変わらない"
    } finally {
        $env:AIBYSS_TEST_REMOVED = $null
        $env:AIBYSS_TEST_KEPT = $null
    }
}

# ─── docker ps の読み取り ─────────────────────────────────────

Invoke-TestCase "ports-column-reads-every-address-form" {
    $mappings = @(ConvertFrom-DockerPortsColumn -Ports "127.0.0.1:6379->6379/tcp, [::]:6379->6379/tcp, :::6380->6379/tcp, 0.0.0.0:8000-8010->8000-8010/tcp, 6381/tcp")
    Assert-Equal 4 $mappings.Count "公開していない 6381/tcp は数えない"
    Assert-Equal "127.0.0.1" $mappings[0].Address
    Assert-Equal "[::]" $mappings[1].Address
    Assert-Equal "::" $mappings[2].Address
    Assert-Equal 6380 $mappings[2].StartPort
    Assert-Equal 8000 $mappings[3].StartPort
    Assert-Equal 8010 $mappings[3].EndPort
}

Invoke-TestCase "ports-column-empty-is-empty" {
    Assert-Equal 0 @(ConvertFrom-DockerPortsColumn -Ports "").Count
}

Invoke-TestCase "loopback-publish-is-not-exposed" {
    $text = "aibyss-voicevox`t127.0.0.1:15021->50021/tcp`naibyss-workspace-redis-1`t127.0.0.1:6379->6379/tcp`n"
    Assert-Equal 0 @(Find-ExposedDockerPublish -PsText $text -Ports @(6379, 15021)).Count
    Assert-Equal 0 @(Find-ExposedDockerPublish -PsText "x`t[::1]:6379->6379/tcp" -Ports @(6379)).Count
}

Invoke-TestCase "all-interface-publish-is-exposed" {
    foreach ($mapping in @("0.0.0.0:6379->6379/tcp", "[::]:6379->6379/tcp", ":::6379->6379/tcp", "192.0.2.10:6379->6379/tcp", "0.0.0.0:6000-7000->6000-7000/tcp")) {
        $found = @(Find-ExposedDockerPublish -PsText "redis`t$mapping" -Ports @(6379, 15021))
        Assert-Equal 1 $found.Count "$mapping を見つける"
        Assert-Equal "redis" $found[0].Container
        Assert-Equal 6379 $found[0].Port
    }
}

Invoke-TestCase "other-containers-and-ports-are-ignored" {
    $text = "other`t0.0.0.0:9000->9000/tcp`nno-ports`t`njust-a-name`n"
    Assert-Equal 0 @(Find-ExposedDockerPublish -PsText $text -Ports @(6379, 15021)).Count
}

Invoke-TestCase "publish-exposure-reads-docker-ps" {
    # --format の全文で比べる。区切りのタブを壊すと、実物では列を分けられず 0.0.0.0 の公開を見落とす。
    [void](Use-FakeDocker -Rules @(@{ match = '^ps --format \{\{\.Names\}\}\\t\{\{\.Ports\}\}$'; stdout = "redis`t0.0.0.0:6379->6379/tcp`n" }))
    $result = Get-DockerPublishExposure -Ports @(6379)
    Assert-True $result.Ok
    Assert-Equal 1 @($result.Exposed).Count
}

Invoke-TestCase "publish-exposure-failure-is-not-a-pass" {
    [void](Use-FakeDocker -Rules @(@{ match = "^ps --format"; exit = 1 }))
    Assert-False (Get-DockerPublishExposure -Ports @(6379)).Ok
}

# ─── docker の状態 ────────────────────────────────────────────

Invoke-TestCase "daemon-ok" {
    [void](Use-FakeDocker -Rules @(@{ match = "^info --format"; stdout = "29.0.0" }))
    Assert-True (Test-DockerDaemon).Ok
}

Invoke-TestCase "daemon-down-is-reported" {
    [void](Use-FakeDocker -Rules @(@{ match = "^info"; exit = 1; stderr = "Cannot connect to the Docker daemon" }))
    $state = Test-DockerDaemon
    Assert-False $state.Ok
    Assert-Match $state.Reason 'exit 1'
}

Invoke-TestCase "docker-missing-is-reported" {
    $emptyDir = New-TestSandbox
    $saved = $env:PATH
    try {
        $env:PATH = $emptyDir
        $state = Test-DockerDaemon
        Assert-False $state.Ok
        Assert-Match $state.Reason 'docker'
    } finally {
        $env:PATH = $saved
    }
}

Invoke-TestCase "container-image-is-read-or-null" {
    # --format の全文で比べる。{{.Image}} を別の項目へ変えると、実物では毎回「固定版と違います」の嘘の赤になる。
    # --filter の値は cmd が ^ を消すので、\S+ で受ける。
    $imageFormat = '^ps -a --filter \S+ --format \{\{\.Image\}\}$'
    [void](Use-FakeDocker -Rules @(@{ match = $imageFormat; stdout = "voicevox/voicevox_engine:cpu-0.26.0`n" }))
    Assert-Equal "voicevox/voicevox_engine:cpu-0.26.0" (Get-DockerContainerImage -Name "aibyss-voicevox")

    [void](Use-FakeDocker -Rules @(@{ match = $imageFormat; stdout = "" }))
    Assert-Equal $null (Get-DockerContainerImage -Name "aibyss-voicevox")
}

Invoke-TestCase "streaming-returns-the-exit-code" {
    [void](Use-FakeDocker -Rules @(@{ match = "^compose up"; stdout = "progress`n"; stderr = "warn`n"; exit = 4 }))
    Assert-Equal 4 (Invoke-DockerStreaming -ArgumentList @("compose", "up"))
}

Invoke-TestCase "streaming-runs-in-the-given-directory" {
    $directory = New-TestSandbox
    $scenario = Use-FakeDocker -Rules @(@{ match = "^compose up"; exit = 0 })
    Assert-Equal 0 (Invoke-DockerStreaming -ArgumentList @("compose", "up") -WorkingDirectory $directory)
    $call = @(Read-FakeToolCalls -Scenario $scenario -Tool "docker")[0]
    Assert-Equal (Resolve-Path -LiteralPath $directory).Path $call.cwd
}

$env:PATH = $realPath
Complete-TestFile -ResultPath $ResultPath
