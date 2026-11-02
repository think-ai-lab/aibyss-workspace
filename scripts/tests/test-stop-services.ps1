# stop-services.ps1 と、止める判定の部品のテスト。
#
# stop-services はプロセスを本当に止めるので、実サービスと実の窓へ絶対に届かないようにする。守りは 4 重にしてある:
#   1. 流すのは stop-services.ps1 の写し。写しの既定のポートは押さえた高位ポート、窓とプロセスのパターンは一致しない
#      値へ書き換えてある（差し替えの読み取りが壊れても、実ポートと実の窓と実のプロセスへは行かない）
#   2. overrides でポートと窓とプロセスのパターンを全部差し替える（足りなければスクリプトが何もせず終わる）
#   3. 子プロセスの PATH から本物の docker を外し、偽物だけが見える状態で流す
#   4. 流す前に、差し替えのパターンに一致するのがこのテストの使い捨てだけだと確かめる。最後に、実物の形のプロセスが
#      消えていないことを確かめる（実サービスが動いている機械で流しても、届いていないことが分かる）
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("net", "failures", "docker", "config", "stop")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

$script:DisposableChildren = [System.Collections.Generic.List[object]]::new()
$script:RealPorts = @(6379, 15021, 8100, 8101, 3200, 18080)

# 実の窓が巻き込まれていないことを最後に確かめるための控え。読むだけで、何も変えない。
$script:RealWindowsBefore = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.MainWindowTitle -match '^aibyss-(c2|v2|irodori)-' } | ForEach-Object { $_.Id })

function Get-DefaultSuiteConfig {
    <#
    .SYNOPSIS
        実スクリプトの既定の設定を返す。配置だけを差し替えるので、手元の .env は読まない。

    .OUTPUTS
        Get-SuiteConfig の結果
    #>
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    return Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath
}

$script:DefaultConfig = Get-DefaultSuiteConfig

function Get-RealServiceProcessId {
    <#
    .SYNOPSIS
        実物の形（既定のパターン）に一致する、動いているプロセスの PID を返す。読むだけで、何も変えない。

    .PARAMETER Processes
        プロセスの一覧。省略すると Win32_Process を読む。

    .OUTPUTS
        int の配列
    #>
    param([object[]]$Processes = @(Get-CimInstance Win32_Process -ErrorAction Stop))

    return @(Find-SuiteServiceProcess -Processes $Processes -Pattern $script:DefaultConfig.ServiceProcessPattern -Names $script:DefaultConfig.ServiceProcessNames | ForEach-Object { [int]$_.ProcessId })
}

function Assert-NoRealServiceLost {
    <#
    .SYNOPSIS
        テストの前にあった実物の形のプロセスが、消えていないことを確かめる。

    .DESCRIPTION
        増えたものは見ない。WHY: このテストは実物の形のプロセスを起動しない。増えるのは、流している間に
        サービスを起動したときだけで、テストの間違いではない。

    .PARAMETER Before
        テストの前の PID。

    .PARAMETER After
        テストの後の PID。
    #>
    param([int[]]$Before = @(), [int[]]$After = @())

    $lost = @($Before | Where-Object { $_ -notin $After })
    Assert-Equal 0 $lost.Count "実物の形のプロセスが消えました: $($lost -join ', ')。テストが届いたか、流している間に止めたかのどちらかです"
}

# 実サービスへ届かないことを最後に確かめるための控え。動いている数も出しておくと、見張りが見ている相手が分かる。
$script:RealServicesBefore = @(Get-RealServiceProcessId)
Write-Host "  実物の形のプロセスを見張ります: $($script:RealServicesBefore.Count) 件" -ForegroundColor Gray

# 動いているサービスのプロセスの実物の形（手元のパスは架空の C:\work へ置き換えた）。uv の連鎖は親から順に並ぶ。
$script:RealServiceShapes = @(
    # C2
    @{ Name = "uv.exe"; CommandLine = '"C:\work\bin\uv.exe" run --frozen uvicorn coral_chronicle.main:app --host 127.0.0.1 --port 8101' },
    @{ Name = "uvicorn.exe"; CommandLine = '"C:\work\repos\aibyss-coral-chronicle\.venv\Scripts\uvicorn.exe" coral_chronicle.main:app --host 127.0.0.1 --port 8101' },
    @{ Name = "python.exe"; CommandLine = '"C:\work\repos\aibyss-coral-chronicle\.venv\Scripts\python.exe" "C:\work\repos\aibyss-coral-chronicle\.venv\Scripts\uvicorn.exe" coral_chronicle.main:app --host 127.0.0.1 --port 8101' },
    @{ Name = "python.exe"; CommandLine = '"C:\work\python\cpython-3.12\python.exe" "C:\work\repos\aibyss-coral-chronicle\.venv\Scripts\uvicorn.exe" coral_chronicle.main:app --host 127.0.0.1 --port 8100' },
    # V2（pnpm と cmd.exe は子の後を追って終わるので含めない）
    @{ Name = "node.exe"; CommandLine = 'node   "C:\work\repos\aibyss-nautilus-v2\node_modules\.bin\\..\.pnpm\tsx@4.21.0\node_modules\tsx\dist\cli.mjs" src/server.ts' },
    @{ Name = "node.exe"; CommandLine = '"C:\Program Files\nodejs\node.exe" --require C:\work\repos\aibyss-nautilus-v2\node_modules\.pnpm\tsx@4.21.0\node_modules\tsx\dist\preflight.cjs --import file:///C:/work/repos/aibyss-nautilus-v2/node_modules/.pnpm/tsx@4.21.0/node_modules/tsx/dist/loader.mjs src/server.ts' },
    # irodori-TTS
    @{ Name = "uv.exe"; CommandLine = '"C:\work\bin\uv.exe" run --directory C:\work\irodori --no-sync python C:\work\repos\aibyss-lab-lounge\sidecar\irodori_server.py --port 18080 --models vd' },
    @{ Name = "python.exe"; CommandLine = '"C:\work\irodori\.venv\Scripts\python.exe" C:\work\repos\aibyss-lab-lounge\sidecar\irodori_server.py --port 18080 --models vd' },
    @{ Name = "python.exe"; CommandLine = '"C:\work\python\cpython-3.10\python.exe" C:\work\repos\aibyss-lab-lounge\sidecar\irodori_server.py --port 18080 --models vd' },
    # V2 の起動の別の書き方。起動の仕方によっては行末に空白が残り、絶対パスで渡すと区切りが円記号で引用符が付く。
    # 見分けられないと、動いている V2 を別のプログラムと言って止められない。
    @{ Name = "node.exe"; CommandLine = 'node   "C:\work\repos\aibyss-nautilus-v2\node_modules\.bin\\..\.pnpm\tsx@4.21.0\node_modules\tsx\dist\cli.mjs" src/server.ts ' },
    @{ Name = "node.exe"; CommandLine = '"C:\Program Files\nodejs\node.exe" "C:\work\repos\aibyss-nautilus-v2\src\server.ts"' }
)

# サービスに似ていても止めてはいけないものの形。
$script:NotServiceShapes = @(
    # 窓の pwsh（サービスを止めれば用が済む。閉じるのは窓を閉じる処理の役目）
    @{ Name = "pwsh.exe"; CommandLine = '"C:\Program Files\PowerShell\7\pwsh.exe" -NoExit -ExecutionPolicy Bypass -EncodedCommand JABIAG8AcwB0AA==' },
    @{ Name = "pwsh.exe"; CommandLine = '"C:\Program Files\PowerShell\7\pwsh.exe" -NoExit -ExecutionPolicy Bypass -Command $Host.UI.RawUI.WindowTitle = ''aibyss-c2-dev''; & ''C:\work\repos\aibyss-coral-chronicle\scripts\run_dev.ps1''' },
    @{ Name = "pwsh.exe"; CommandLine = '"C:\Program Files\PowerShell\7\pwsh.exe" -NoExit -ExecutionPolicy Bypass -Command $Host.UI.RawUI.WindowTitle = ''aibyss-irodori-dev''; & ''C:\work\repos\aibyss-lab-lounge\scripts\run_irodori_sidecar.ps1''' },
    # L2 の窓と本体（aibyss stop は L2 を止めない）
    @{ Name = "cmd.exe"; CommandLine = 'cmd  /k pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\work\repos\aibyss-lab-lounge\scripts\run_dev.ps1" -WakeBackend bg-continuous -MaxTurns 0' },
    @{ Name = "pwsh.exe"; CommandLine = 'pwsh -NoProfile -ExecutionPolicy Bypass -File "C:\work\repos\aibyss-lab-lounge\scripts\run_dev.ps1" -WakeBackend bg-continuous -MaxTurns 0' },
    @{ Name = "uv.exe"; CommandLine = '"C:\work\bin\uv.exe" run --frozen --all-extras python -m lab_lounge.run_loop --wake-backend bg-continuous' },
    @{ Name = "python.exe"; CommandLine = '"C:\work\repos\aibyss-lab-lounge\.venv\Scripts\python.exe" -m lab_lounge.run_loop --wake-backend bg-continuous' },
    # V2 の途中の cmd.exe と pnpm（子の後を追って終わる）
    @{ Name = "cmd.exe"; CommandLine = 'C:\Windows\system32\cmd.exe /d /s /c tsx src/server.ts' },
    @{ Name = "node.exe"; CommandLine = '"C:\Program Files\nodejs\node.exe" "C:\work\pnpm\bin\pnpm.cjs" dev' },
    # V2 のテスト
    @{ Name = "node.exe"; CommandLine = 'node "C:\work\repos\aibyss-nautilus-v2\node_modules\vitest\vitest.mjs" run src/__tests__/server.routes.test.ts' },
    @{ Name = "node.exe"; CommandLine = 'node "C:\work\repos\aibyss-nautilus-v2\node_modules\vitest\vitest.mjs" run' },
    # V2 のリポジトリで同じファイルを引数に取る別のツール。行末まで比べるので、後ろに引数があれば外れる。
    @{ Name = "node.exe"; CommandLine = 'node "C:\work\repos\aibyss-nautilus-v2\node_modules\eslint\bin\eslint.js" src/server.ts --fix' },
    # 名前の一部が src のディレクトリ（サービスの src/server.ts ではない）
    @{ Name = "node.exe"; CommandLine = 'node "C:\work\repos\aibyss-nautilus-v2\node_modules\tsx\dist\cli.mjs" oldsrc/server.ts' },
    # C2 のパッケージを読むだけの python（uvicorn へ渡すアプリの指定ではない）
    @{ Name = "python.exe"; CommandLine = '"C:\work\repos\aibyss-coral-chronicle\.venv\Scripts\python.exe" -c "import coral_chronicle"' },
    # irodori-TTS のテスト
    @{ Name = "python.exe"; CommandLine = '"C:\work\repos\aibyss-lab-lounge\.venv\Scripts\python.exe" -m pytest tests/test_irodori_server.py' },
    # irodori-TTS の本体の別の処理（サイドカーではない。止めると音声の生成の途中で落ちる）
    @{ Name = "python.exe"; CommandLine = '"C:\work\irodori\.venv\Scripts\python.exe" C:\work\irodori\infer.py --text hello' },
    # 検索語にサービスの文字列を含むシェルとエディタ
    @{ Name = "pwsh.exe"; CommandLine = 'pwsh -NoProfile -Command Select-String -Path README.md -Pattern coral_chronicle.main:app' },
    @{ Name = "pwsh.exe"; CommandLine = 'pwsh -NoProfile -Command Get-ChildItem C:\work\repos\aibyss-nautilus-v2 src/server.ts' },
    @{ Name = "bash.exe"; CommandLine = 'bash -c "grep -rn irodori_server.py ."' },
    @{ Name = "bash.exe"; CommandLine = 'bash -c "grep -n listen C:/work/repos/aibyss-nautilus-v2 src/server.ts"' },
    @{ Name = "Code.exe"; CommandLine = '"C:\work\Code.exe" "C:\work\repos\aibyss-nautilus-v2\src\server.ts"' },
    # コマンドラインを読めないプロセス（管理者の窓のものなど）
    @{ Name = "python.exe"; CommandLine = "" },
    @{ Name = "node.exe"; CommandLine = $null }
)

function New-StopScriptCopy {
    <#
    .SYNOPSIS
        既定のポートと窓とプロセスのパターンを安全な値へ書き換えた stop-services.ps1 の写しを作る。

    .DESCRIPTION
        書き換える行が見つからなければ例外にする（書き換えないまま流さないように）。
        WHY: stop はコマンドラインのパターンでプロセスを探して止める。既定のパターンのままだと、写しでも実サービスを止める。

    .OUTPUTS
        PSCustomObject（Script, WsDir）
    #>
    $wsDir = Join-Path (New-TestSandbox) "aibyss-workspace"
    $scriptsDir = Join-Path $wsDir "scripts"
    New-Item -ItemType Directory -Force -Path (Join-Path $scriptsDir "lib") | Out-Null
    Copy-Item -LiteralPath (Join-Path $script:ScriptsDir "stop-services.ps1") -Destination $scriptsDir
    Get-ChildItem -LiteralPath (Join-Path $script:ScriptsDir "lib") -File -Filter "*.ps1" | Copy-Item -Destination (Join-Path $scriptsDir "lib")

    $configPath = Join-Path $scriptsDir "lib/config.ps1"
    $text = [System.IO.File]::ReadAllText($configPath)
    $portsPattern = '\$ports = @\{ Redis = 6379; Voicevox = 15021; C2Dev = 8101; C2Prod = 8100; V2Dev = 3200; V2Prod = 3200; Irodori = 18080 \}'
    $windowPattern = '\$windowTitlePattern = "\^aibyss-\(c2\|v2\|irodori\)-"'
    $servicePattern = '(?m)^\s*\$serviceProcessPattern = .*$'
    $serviceNamesPattern = '(?m)^\s*\$serviceProcessNames = .*$'
    foreach ($pattern in @($portsPattern, $windowPattern, $servicePattern, $serviceNamesPattern)) {
        if (-not [regex]::IsMatch($text, $pattern)) {
            throw "写しの書き換えの対象が見つかりません: $pattern"
        }
    }
    $safePorts = '$ports = @{ Redis = ' + (New-ReservedTcpPort) + '; Voicevox = ' + (New-ReservedTcpPort) + '; C2Dev = ' + (New-ReservedTcpPort) + '; C2Prod = ' + (New-ReservedTcpPort) + '; V2Dev = ' + (New-ReservedTcpPort) + '; V2Prod = ' + (New-ReservedTcpPort) + '; Irodori = ' + (New-ReservedTcpPort) + ' }'
    $text = [regex]::Replace($text, $portsPattern, { param($match) $safePorts })
    $text = [regex]::Replace($text, $windowPattern, { param($match) '$windowTitlePattern = "^aibyss-no-such-window-copy$"' })
    $text = [regex]::Replace($text, $servicePattern, { param($match) '    $serviceProcessPattern = "^aibyss-no-such-process-copy$"' })
    $text = [regex]::Replace($text, $serviceNamesPattern, { param($match) '    $serviceProcessNames = @("aibyss-no-such-process-copy.exe")' })
    [System.IO.File]::WriteAllText($configPath, $text, [System.Text.UTF8Encoding]::new($false))
    return [pscustomobject]@{ Script = Join-Path $scriptsDir "stop-services.ps1"; WsDir = $wsDir }
}

$script:StopCopy = New-StopScriptCopy
$script:StopCopyDir = Split-Path -Parent $script:StopCopy.Script

function New-StopFixture {
    <#
    .SYNOPSIS
        偽のリポジトリの配置と、全部を差し替える overrides を作る。

    .PARAMETER Ports
        既定（押さえた閉じたポート）の代わりに使うポート。

    .PARAMETER DefaultPorts
        ports の代わりに default_ports で差し替えるポート（各サービスの .env からポートを読むテスト用）。

    .PARAMETER V2EnvLines
        V2 の .env の行。

    .PARAMETER C2EnvLines
        C2 の .env の行。

    .PARAMETER Omit
        overrides から外すキー（window_title_pattern, service_process_pattern, ports.<キー>, repo_root）。

    .PARAMETER Services
        Suite のサービスとして扱う使い捨て（Start-DisposableListener の結果）。ここにないものは別のプログラムになる。

    .PARAMETER L2Processes
        L2 の run_loop として扱う使い捨て。

    .OUTPUTS
        PSCustomObject（Dir, RepoRoot, Ports, OverridesPath）
    #>
    param(
        [hashtable]$Ports = @{},
        [hashtable]$DefaultPorts = @{},
        [string[]]$V2EnvLines = @(),
        [string[]]$C2EnvLines = @(),
        [string[]]$Omit = @(),
        [object[]]$Services = @(),
        [object[]]$L2Processes = @()
    )

    $sandbox = New-TestSandbox
    $repoRoot = Join-Path $sandbox "repos"
    $v2Dir = Join-Path $repoRoot "aibyss-nautilus-v2"
    $c2Dir = Join-Path $repoRoot "aibyss-coral-chronicle"
    New-Item -ItemType Directory -Force -Path $v2Dir, $c2Dir | Out-Null
    if ($V2EnvLines.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $v2Dir ".env") -Value $V2EnvLines -Encoding UTF8
    }
    if ($C2EnvLines.Count -gt 0) {
        Set-Content -LiteralPath (Join-Path $c2Dir ".env") -Value $C2EnvLines -Encoding UTF8
    }

    $allPorts = @{}
    foreach ($name in @("Redis", "Voicevox", "C2Dev", "C2Prod", "V2", "Irodori")) {
        $allPorts[$name] = if ($Ports.ContainsKey($name)) { $Ports[$name] } elseif ($DefaultPorts.ContainsKey($name)) { $DefaultPorts[$name] } else { New-ReservedTcpPort }
        if ($allPorts[$name] -in $script:RealPorts) {
            throw "実ポートへ向けています: $name = $($allPorts[$name])"
        }
    }

    $overrides = @{
        repo_root            = $repoRoot
        ports                = @{}
        # GUID 入りなので、どの実の窓のタイトルとも一致しない。
        window_title_pattern = "^aibyss-test-$([guid]::NewGuid().ToString('N'))$"
        # 使い捨ては pwsh なので名前も差し替える。印は GUID なので、どの実のプロセスとも一致しない。
        service_process_pattern = if ($Services.Count -gt 0) { @($Services | ForEach-Object { $_.Marker }) -join "|" } else { "aibyss-test-no-service-$([guid]::NewGuid().ToString('N'))" }
        service_process_names = @("pwsh.exe")
        # 実の L2 が動いていても知らせの有無が変わらないように、L2 の形も差し替える。
        l2_process_pattern   = if ($L2Processes.Count -gt 0) { @($L2Processes | ForEach-Object { $_.Marker }) -join "|" } else { "aibyss-test-no-l2-$([guid]::NewGuid().ToString('N'))" }
        l2_process_names     = @("pwsh.exe")
        connect_timeout_ms   = 300
    }
    foreach ($name in $allPorts.Keys) {
        if ("ports.$name" -notin $Omit -and -not $DefaultPorts.ContainsKey($name)) {
            $overrides.ports[$name] = $allPorts[$name]
        }
    }
    if ($DefaultPorts.Count -gt 0) {
        $overrides["default_ports"] = @{}
        foreach ($name in $DefaultPorts.Keys) {
            $overrides.default_ports[$name] = $DefaultPorts[$name]
        }
    }
    foreach ($key in @("repo_root", "window_title_pattern", "service_process_pattern")) {
        if ($key -in $Omit) {
            $overrides.Remove($key)
        }
    }
    $overridesPath = Join-Path $sandbox "overrides.json"
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    return [pscustomobject]@{ Dir = $sandbox; RepoRoot = $repoRoot; Ports = $allPorts; OverridesPath = $overridesPath }
}

function Get-PathWithoutRealDocker {
    <#
    .SYNOPSIS
        本物の docker のある場所を外した PATH を返す。

    .DESCRIPTION
        WHY: fake-tools が先頭にあれば偽物が呼ばれるが、stop は状態を変えるコマンドを流すので、
        偽物が消えたときに本物へ届かないようにしておく。

    .OUTPUTS
        string
    #>
    $kept = @($env:PATH -split ';' | Where-Object { $_ -and -not (Test-Path -LiteralPath (Join-Path $_ "docker.exe")) -and -not (Test-Path -LiteralPath (Join-Path $_ "docker.cmd")) })
    return (@($script:FakeToolsDir) + $kept) -join ';'
}

function Get-StoppedDockerRule {
    <#
    .SYNOPSIS
        デーモンは動いていて、VOICEVOX のコンテナは動いていないときの docker の振る舞いを返す。

    .PARAMETER Override
        先頭に足す振る舞い（先に一致したものが使われる）。

    .OUTPUTS
        hashtable の配列
    #>
    param([hashtable[]]$Override = @())
    return @($Override) + @(
        @{ match = "^info"; stdout = "29.0.0" },
        @{ match = "^ps --filter"; stdout = "" }
    )
}

function Assert-OverridesReachOnlyDisposables {
    <#
    .SYNOPSIS
        差し替えのパターンに一致するのが、このテストの使い捨てだけであることを確かめる。違えば例外にして流さない。

    .DESCRIPTION
        WHY: stop はコマンドラインのパターンでプロセスを探して止める。写しでも、パターンが実のプロセスに当たれば
        実サービスを止める。流す前に、読むだけで確かめる。

    .PARAMETER OverridesPath
        差し替えの JSON。パターンを差し替えていないものは、スクリプトが何もせずに終わるので確かめない。

    .PARAMETER Processes
        プロセスの一覧。省略すると Win32_Process を読む。

    .PARAMETER OwnIds
        このテストの使い捨ての PID。省略すると起動した分を使う。
    #>
    param(
        [Parameter(Mandatory)][string]$OverridesPath,
        [object[]]$Processes = @(Get-CimInstance Win32_Process -ErrorAction Stop),
        [int[]]$OwnIds = @($script:DisposableChildren | ForEach-Object { $_.Id })
    )

    $overrides = Get-Content -LiteralPath $OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    if (-not $overrides.ContainsKey("service_process_pattern")) {
        return
    }
    $names = if ($overrides.ContainsKey("service_process_names")) { @($overrides["service_process_names"]) } else { $script:DefaultConfig.ServiceProcessNames }
    $strangers = @(Find-SuiteServiceProcess -Processes $Processes -Pattern $overrides["service_process_pattern"] -Names $names | Where-Object { [int]$_.ProcessId -notin $OwnIds })
    if ($strangers.Count -gt 0) {
        throw "差し替えのパターンが、このテストのものではないプロセスに一致するので流しません: $(@($strangers | ForEach-Object { "$($_.Name) PID=$($_.ProcessId)" }) -join ', ')"
    }
}

function Invoke-StopServices {
    <#
    .SYNOPSIS
        偽のコマンドだけが見える状態で、stop-services.ps1 の写しを流す。

    .PARAMETER Fixture
        New-StopFixture の結果。

    .PARAMETER DockerRules
        docker の振る舞い。

    .PARAMETER Arguments
        追加の引数。

    .PARAMETER ScriptPath
        流す写し。既定は New-StopScriptCopy の写し。

    .OUTPUTS
        PSCustomObject（ExitCode, Text, Scenario）
    #>
    param($Fixture, [hashtable[]]$DockerRules = (Get-StoppedDockerRule), [string[]]$Arguments = @(), [string]$ScriptPath = $script:StopCopy.Script)

    Assert-True (Test-Path -LiteralPath (Join-Path $script:FakeToolsDir "docker.cmd")) "偽の docker がないまま流さない"
    Assert-OverridesReachOnlyDisposables -OverridesPath $Fixture.OverridesPath
    $scenario = New-FakeToolScenario -Directory $Fixture.Dir -Rules @{ docker = $DockerRules }
    $environment = Get-FakeToolEnvironment -Scenario $scenario -Extra @{ PATH = Get-PathWithoutRealDocker }
    $result = Invoke-ChildScript -ScriptPath $ScriptPath -Environment $environment -Arguments (@("-OverridesPath", $Fixture.OverridesPath) + $Arguments)
    $text = "$($result.StdOut)`n$($result.StdErr)"
    Assert-NotMatch $text 'を閉じる' "テストのパターンに一致する窓はない"
    return [pscustomobject]@{ ExitCode = $result.ExitCode; Text = $text; Scenario = $scenario }
}

function Start-DisposableListener {
    <#
    .SYNOPSIS
        高位ポートで listen する使い捨ての pwsh を起動する。stop-services が本当に止める相手。

    .DESCRIPTION
        上限の秒数で自分で終わるので、テストが途中で落ちても残らない。
        コマンドラインに GUID の印を持つ。New-StopFixture の -Services へ渡すと、この印で Suite のサービスとして扱う。

    .PARAMETER Address
        待ち受けるアドレス。

    .PARAMETER Port
        ポート。省略すると空きを選ぶ。

    .PARAMETER AlsoAddress
        同じポートで待ち受ける 2 つ目のアドレス（1 つのプロセスが一覧に 2 行を持つ形）。

    .PARAMETER ClosesConnections
        受け付けた接続を、こちらから先に閉じる（相手の接続を受けたサービスが閉じたときと同じ）。

    .OUTPUTS
        PSCustomObject（Process, Port, Marker）
    #>
    param([string]$Address = "127.0.0.1", [int]$Port = 0, [string]$AlsoAddress = "", [switch]$ClosesConnections)

    if ($Port -eq 0) {
        $Port = Get-FreeTcpPort
    }
    if ($Port -in $script:RealPorts) {
        throw "実ポートです: $Port"
    }
    $marker = "aibyss-test-svc-$([guid]::NewGuid().ToString('N'))"
    $serve = if ($ClosesConnections) {
        "`$end = (Get-Date).AddSeconds(120); while ((Get-Date) -lt `$end) { if (`$l.Pending()) { `$l.AcceptTcpClient().Close() } else { Start-Sleep -Milliseconds 20 } }"
    } else {
        "Start-Sleep -Seconds 120"
    }
    $second = if ($AlsoAddress) { "`$l2 = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse('$AlsoAddress'), $Port); `$l2.Start(); " } else { "" }
    $code = "`$marker = '$marker'; $second`$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Parse('$Address'), $Port); `$l.Start(); $serve"
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new((Get-Process -Id $PID).Path)
    foreach ($argument in @("-NoProfile", "-NonInteractive", "-Command", $code)) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $process = [System.Diagnostics.Process]::Start($startInfo)
    $script:DisposableChildren.Add($process)

    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-TcpPort -Address $Address -Port $Port -TimeoutMs 300)) {
        if ((Get-Date) -ge $deadline -or $process.HasExited) {
            throw "使い捨てのプロセスが listen しませんでした"
        }
        Start-Sleep -Milliseconds 100
    }
    return [pscustomobject]@{ Process = $process; Port = $Port; Marker = $marker }
}

function Start-DisposableChain {
    <#
    .SYNOPSIS
        親の pwsh と、待ち受ける子の pwsh を起動する（サービスの uv から python までの連鎖と同じ形）。

    .DESCRIPTION
        親は子を待つだけで、子が終われば後を追って終わる。どちらもコマンドラインに印を持つ（スクリプトの名前に入れる）。
        上限の秒数で自分で終わるので、テストが途中で落ちても残らない。

    .OUTPUTS
        PSCustomObject（Parent, Child, Port, Marker）
    #>
    $port = Get-FreeTcpPort
    if ($port -in $script:RealPorts) {
        throw "実ポートです: $port"
    }
    $marker = "aibyss-test-svc-$([guid]::NewGuid().ToString('N'))"
    $sandbox = New-TestSandbox
    $pwsh = (Get-Process -Id $PID).Path
    $childPidPath = Join-Path $sandbox "child.pid"
    $childScript = Join-Path $sandbox "$marker-child.ps1"
    $parentScript = Join-Path $sandbox "$marker-parent.ps1"
    Set-Content -LiteralPath $childScript -Encoding UTF8 -Value "Set-Content -LiteralPath '$childPidPath' -Value `$PID; `$l = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $port); `$l.Start(); Start-Sleep -Seconds 120"
    Set-Content -LiteralPath $parentScript -Encoding UTF8 -Value "& '$pwsh' -NoProfile -NonInteractive -File '$childScript'"

    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($pwsh)
    foreach ($argument in @("-NoProfile", "-NonInteractive", "-File", $parentScript)) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $parent = [System.Diagnostics.Process]::Start($startInfo)
    $script:DisposableChildren.Add($parent)

    $deadline = (Get-Date).AddSeconds(30)
    while (-not (Test-TcpPort -Port $port -TimeoutMs 300) -or -not (Test-Path -LiteralPath $childPidPath)) {
        if ((Get-Date) -ge $deadline -or $parent.HasExited) {
            throw "使い捨ての連鎖が listen しませんでした"
        }
        Start-Sleep -Milliseconds 100
    }
    $child = Get-Process -Id ([int](Get-Content -LiteralPath $childPidPath -Raw))
    $script:DisposableChildren.Add($child)
    return [pscustomobject]@{ Parent = $parent; Child = $child; Port = $port; Marker = $marker }
}

function Stop-DisposableListeners {
    <#
    .SYNOPSIS
        残っている使い捨てのプロセスを止める。
    #>
    foreach ($process in $script:DisposableChildren) {
        if (-not $process.HasExited) {
            $process.Kill()
        }
    }
    $script:DisposableChildren.Clear()
}

# ─── 1 つのポートを止める判定 ─────────────────────────────────

Invoke-TestCase "closed-port-is-already-stopped-without-looking-for-an-owner" {
    $failures = New-FailureList
    $looked = [ref]0
    $outcome = Stop-ListeningService -Label "C2" -Port (New-ReservedTcpPort) -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { $looked.Value++ } -IsSuiteOwner { throw "確かめない" } -StopProcess { throw "止めない" }
    Assert-Equal "already-stopped" $outcome
    Assert-Equal 0 $looked.Value "閉じていれば持ち主を探さない"
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "open-port-without-an-owner-is-a-failure-not-stopped" {
    # 一覧が listener を返さないだけで、動いているのに「停止済み」と言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $looked = [ref]0
    $stopped = [ref]$false
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -OwnerAttempts 3 -OwnerIntervalMs 10 `
        -FindOwner { $looked.Value++; @() } -IsSuiteOwner { $true } -StopProcess { $stopped.Value = $true }
    Assert-Equal "failed" $outcome
    Assert-Equal 3 $looked.Value "上限まで読み直す"
    Assert-False $stopped.Value
    Assert-Equal "C2" $failures[0].Name
    Assert-Match $failures[0].Reason "port $port は開いています"
}

Invoke-TestCase "owner-found-on-a-later-try-is-stopped" {
    $port = Get-FreeTcpPort
    $listener = Start-FakeTcpListener -Port $port
    $failures = New-FailureList
    $looked = [ref]0
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -OwnerIntervalMs 10 `
        -FindOwner { $looked.Value++; if ($looked.Value -ge 3) { @(4242) } else { @() } } -IsSuiteOwner { $true } `
        -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId); $listener.Stop() }
    Assert-Equal "stopped" $outcome
    Assert-Equal 3 $looked.Value
    Assert-Equal 4242 $stoppedIds[0]
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "every-owner-of-the-port-is-stopped" {
    $port = Get-FreeTcpPort
    $listener = Start-FakeTcpListener -Port $port
    $failures = New-FailureList
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242, 4243) } -IsSuiteOwner { $true } -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId); if ($stoppedIds.Count -eq 2) { $listener.Stop() } }
    Assert-Equal "stopped" $outcome
    Assert-Equal 2 $stoppedIds.Count
}

Invoke-TestCase "stop-error-is-a-failure" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242) } -IsSuiteOwner { $true } -StopProcess { throw "access denied" }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason '4242'
    Assert-Match $failures[0].Reason 'access denied'
}

Invoke-TestCase "port-still-open-after-stopping-is-a-failure" {
    # Stop-Process が成功しても、ポートが閉じるまでは止まったと言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -CloseTimeoutSec 1 `
        -FindOwner { @(4242) } -IsSuiteOwner { $true } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "1 秒待っても port $port が閉じません"
}

Invoke-TestCase "port-still-open-on-a-specific-address-is-a-failure" {
    # 特定の NIC だけで待ち受ける V2 は、127.0.0.1 で確かめると閉じて見える。同じアドレスで確かめないと、
    # 動いたままなのに止まったと言ってしまう。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.2")
    $failures = New-FailureList
    $outcome = Stop-ListeningService -Label "V2 HUD" -Address "127.0.0.2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -CloseTimeoutSec 1 `
        -FindOwner { @(4242) } -IsSuiteOwner { $true } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "1 秒待っても port $port が閉じません"
}

Invoke-TestCase "owner-that-is-not-a-suite-service-is-listed-and-left-alone" {
    # ポートが同じだけの別のプログラムを止めない。一覧に名前と PID を出す。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $askedIds = [System.Collections.Generic.List[int]]::new()
    $stopCalled = [ref]$false
    $outcome = Stop-ListeningService -Label "V2 HUD" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242) } -IsSuiteOwner { param($ProcessId) $askedIds.Add($ProcessId); $false } -StopProcess { $stopCalled.Value = $true }
    Assert-Equal "failed" $outcome
    Assert-Equal 4242 $askedIds[0] "持ち主の PID を確かめる"
    Assert-False $stopCalled.Value
    Assert-Equal "V2 HUD" $failures[0].Name
    Assert-Match $failures[0].Reason "port $port は .* PID=4242 が使っています。Suite のサービスではないので止めません"
}

Invoke-TestCase "owner-that-cannot-be-checked-is-left-alone" {
    # WMI の失敗など。Suite のサービスだと確かめられないものを止めない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $stopCalled = [ref]$false
    $outcome = Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 `
        -FindOwner { @(4242) } -IsSuiteOwner { throw "WMI が読めません" } -StopProcess { $stopCalled.Value = $true }
    Assert-Equal "failed" $outcome
    Assert-False $stopCalled.Value
    Assert-Match $failures[0].Reason "Suite のサービスではないので止めません"
}

Invoke-TestCase "only-the-suite-owner-of-a-shared-port-is-stopped" {
    # 別のプログラムが残るのでポートは閉じない。閉じるのを待たずに失敗を返す。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $failures = New-FailureList
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $started = Get-Date
    $output = @(Stop-ListeningService -Label "C2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -CloseTimeoutSec 30 `
        -FindOwner { @(4242, 4243) } -IsSuiteOwner { param($ProcessId) $ProcessId -eq 4242 } -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId) } 6>&1)
    Assert-Equal "failed" "$($output[-1])"
    # 止めたものは緑で名前を出す。出さないと、赤い一覧だけを読んで何も止まっていないと思ってしまう。
    Assert-Match ($output -join "`n") "C2 \(port $port, .*PID=4242\): 停止"
    Assert-Equal "4242" ($stoppedIds -join ",")
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason "PID=4243 が使っています"
    Assert-True (((Get-Date) - $started).TotalSeconds -lt 20) "閉じるのを待たない"
}

Invoke-TestCase "find-owner-receives-the-address" {
    # 接続で確かめたアドレスの持ち主を探す。別のアドレスの同じポートを巻き込まないように。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.2")
    $failures = New-FailureList
    $received = [ref]""
    $outcome = Stop-ListeningService -Label "V2 HUD" -Address "127.0.0.2" -Port $port -Failures $failures -ConnectTimeoutMs 200 -OwnerAttempts 1 `
        -FindOwner { param($Port, $Address) $received.Value = "${Address}:$Port"; @() } -IsSuiteOwner { $true } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Equal "127.0.0.2:$port" $received.Value
}

# ─── 持ち主の行の選び方 ───────────────────────────────────────

Invoke-TestCase "owner-rows-are-narrowed-to-the-address" {
    # 一覧の行は Get-NetTCPConnection と同じ形。State が空の環境があるので、空の行も待ち受けとして読む。
    $rows = @(
        [pscustomobject]@{ LocalAddress = "127.0.0.1"; RemotePort = 0; State = "Listen"; OwningProcess = 11 },
        [pscustomobject]@{ LocalAddress = "127.0.0.2"; RemotePort = 0; State = "Listen"; OwningProcess = 12 },
        [pscustomobject]@{ LocalAddress = "0.0.0.0"; RemotePort = 0; State = ""; OwningProcess = 13 },
        [pscustomobject]@{ LocalAddress = "::"; RemotePort = 0; State = ""; OwningProcess = 14 },
        [pscustomobject]@{ LocalAddress = "::1"; RemotePort = 0; State = "Listen"; OwningProcess = 15 },
        # 接続の行と bind だけの行は待ち受けではない。
        [pscustomobject]@{ LocalAddress = "127.0.0.1"; RemotePort = 50000; State = "Established"; OwningProcess = 16 },
        [pscustomobject]@{ LocalAddress = "127.0.0.1"; RemotePort = 50001; State = "TimeWait"; OwningProcess = 0 },
        [pscustomobject]@{ LocalAddress = "127.0.0.1"; RemotePort = 0; State = "Bound"; OwningProcess = 17 }
    )
    Assert-Equal "11,13,14" (@(Select-PortOwnerId -Rows $rows -Address "127.0.0.1") -join ",")
    Assert-Equal "12,13,14" (@(Select-PortOwnerId -Rows $rows -Address "127.0.0.2") -join ",")
    Assert-Equal "11,13,14" (@(Select-PortOwnerId -Rows $rows -Address "127.1") -join ",") "別の書き方でも同じアドレスとして比べる"
    # 名前は一覧の行と比べられないので絞らない。
    Assert-Equal "11,12,13,14,15" (@(Select-PortOwnerId -Rows $rows -Address "hud.example") -join ",")
    Assert-Equal "11,12,13,14,15" (@(Select-PortOwnerId -Rows $rows) -join ",")
    Assert-Equal 0 @(Select-PortOwnerId -Rows @() -Address "127.0.0.1").Count
}

Invoke-TestCase "owner-rows-of-one-process-count-once" {
    # 全 NIC で IPv4 と IPv6 を別々に待ち受けるプロセスは 2 行を持つ。どちらも指定のアドレスの候補になる。
    $rows = @(
        [pscustomobject]@{ LocalAddress = "0.0.0.0"; RemotePort = 0; State = "Listen"; OwningProcess = 11 },
        [pscustomobject]@{ LocalAddress = "::"; RemotePort = 0; State = "Listen"; OwningProcess = 11 }
    )
    Assert-Equal "11" (@(Select-PortOwnerId -Rows $rows -Address "127.0.0.1") -join ",")
}

Invoke-TestCase "a-process-with-two-rows-is-stopped-once" {
    # 同じ PID を 2 回止めると、2 回目の Stop-Process が失敗して、止まっているのに赤くなる。一覧の行は本物を読む。
    # WHY: loopback で 2 行を持たせるには別のアドレスが要り、アドレスで絞るとここへ届かないので、絞らない形（V2_HUD_HOST が
    # 名前のとき）で流す。全 NIC で待ち受けると、機械によってファイアウォールの確認が出る。
    $child = Start-DisposableListener -AlsoAddress "127.0.0.2"
    $twoRows = @()
    $deadline = (Get-Date).AddSeconds(10)
    while ($twoRows.Count -lt 2 -and (Get-Date) -lt $deadline) {
        $twoRows = @(Get-NetTCPConnection -LocalPort $child.Port -ErrorAction SilentlyContinue | Where-Object { $_.RemotePort -eq 0 })
    }
    Assert-Equal 2 $twoRows.Count "前提: 一覧に 2 行が見える"
    $failures = New-FailureList
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-ListeningService -Label "V2 HUD" -Port $child.Port -Failures $failures -ConnectTimeoutMs 300 `
        -FindOwner { Select-PortOwnerId -Rows $twoRows -Address "hud.example" } -IsSuiteOwner { $true } `
        -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId); Stop-Process -Id $ProcessId -Force -ErrorAction Stop }
    Assert-Equal "stopped" $outcome ($failures | Out-String)
    Assert-Equal "$($child.Process.Id)" ($stoppedIds -join ",")
    Assert-Equal 0 $failures.Count
}

# ─── サービスのプロセスの見分け方 ─────────────────────────────

Invoke-TestCase "default-service-pattern-matches-the-real-shapes" {
    foreach ($shape in $script:RealServiceShapes) {
        Assert-True (Test-SuiteServiceProcess -Name $shape.Name -CommandLine $shape.CommandLine -Pattern $script:DefaultConfig.ServiceProcessPattern -Names $script:DefaultConfig.ServiceProcessNames) "$($shape.Name): $($shape.CommandLine)"
    }
}

Invoke-TestCase "default-service-pattern-leaves-everything-else-alone" {
    foreach ($shape in $script:NotServiceShapes) {
        Assert-False (Test-SuiteServiceProcess -Name $shape.Name -CommandLine $shape.CommandLine -Pattern $script:DefaultConfig.ServiceProcessPattern -Names $script:DefaultConfig.ServiceProcessNames) "$($shape.Name): $($shape.CommandLine)"
    }
}

Invoke-TestCase "process-names-compare-without-case" {
    # Win32_Process の Name は大文字で返ることがある。
    $pattern = $script:DefaultConfig.ServiceProcessPattern
    Assert-True (Test-SuiteServiceProcess -Name "Python.EXE" -CommandLine $script:RealServiceShapes[2].CommandLine -Pattern $pattern -Names $script:DefaultConfig.ServiceProcessNames)
}

Invoke-TestCase "find-suite-service-process-picks-from-the-list" {
    # 一覧は呼び出し側が渡すので、本物のプロセスに触らずに確かめられる。
    $processes = @(
        [pscustomobject]@{ ProcessId = 1; ParentProcessId = 0; Name = "python.exe"; CommandLine = "python -m svc-mark" },
        [pscustomobject]@{ ProcessId = 2; ParentProcessId = 1; Name = "pwsh.exe"; CommandLine = "pwsh svc-mark" },
        [pscustomobject]@{ ProcessId = 3; ParentProcessId = 1; Name = "python.exe"; CommandLine = "python other" },
        [pscustomobject]@{ ProcessId = 4; ParentProcessId = 1; Name = "uv.exe"; CommandLine = "uv run svc-mark" },
        [pscustomobject]@{ ProcessId = 5; ParentProcessId = 1; Name = "python.exe"; CommandLine = $null }
    )
    $found = @(Find-SuiteServiceProcess -Processes $processes -Pattern "svc-mark" -Names @("python.exe", "uv.exe") | ForEach-Object { $_.ProcessId })
    Assert-Equal "1,4" ($found -join ",")

    $excluded = @(Find-SuiteServiceProcess -Processes $processes -Pattern "svc-mark" -Names @("python.exe", "uv.exe") -ExcludeIds @(4) | ForEach-Object { $_.ProcessId })
    Assert-Equal "1" ($excluded -join ",")

    Assert-Equal 0 @(Find-SuiteServiceProcess -Processes @() -Pattern "svc-mark" -Names @("python.exe")).Count "一覧が空なら何も選ばない"
}

Invoke-TestCase "default-l2-pattern-matches-only-the-run-loop" {
    $pattern = $script:DefaultConfig.L2ProcessPattern
    $names = $script:DefaultConfig.L2ProcessNames
    Assert-True (Test-SuiteServiceProcess -Name "python.exe" -CommandLine '"C:\work\repos\aibyss-lab-lounge\.venv\Scripts\python.exe" -m lab_lounge.run_loop --wake-backend bg-continuous' -Pattern $pattern -Names $names)
    Assert-False (Test-SuiteServiceProcess -Name "python.exe" -CommandLine '"C:\work\repos\aibyss-lab-lounge\.venv\Scripts\python.exe" -m lab_lounge.preflight --static --profile dev' -Pattern $pattern -Names $names)
    Assert-False (Test-SuiteServiceProcess -Name "pwsh.exe" -CommandLine 'pwsh -Command Select-String lab_lounge.run_loop' -Pattern $pattern -Names $names)
}

Invoke-TestCase "the-stop-copy-cannot-reach-real-shapes-by-default" {
    # 差し替えの読み取りが壊れたときの最後の守り。写しの config.ps1 の既定を、写しの関数で読んで確かめる。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $copyConfig = & {
        . (Join-Path $script:StopCopyDir "lib/config.ps1")
        Get-SuiteConfig -ScriptsDir $script:StopCopyDir -OverridesPath $overridesPath
    }
    foreach ($shape in $script:RealServiceShapes) {
        Assert-False (Test-SuiteServiceProcess -Name $shape.Name -CommandLine $shape.CommandLine -Pattern $copyConfig.ServiceProcessPattern -Names $copyConfig.ServiceProcessNames) "写しの既定が一致します: $($shape.CommandLine)"
    }
    Assert-NotMatch "aibyss-c2-dev" $copyConfig.WindowTitlePattern
    foreach ($name in $copyConfig.Ports.Keys) {
        Assert-True ($copyConfig.Ports[$name] -notin $script:RealPorts) "写しの既定のポートが実ポートです: $name"
    }
}

Invoke-TestCase "the-watch-sees-a-lost-process" {
    Assert-NoRealServiceLost -Before @(1, 2) -After @(1, 2, 3)
    Assert-NoRealServiceLost -Before @() -After @()
    Assert-Throws { Assert-NoRealServiceLost -Before @(1, 2) -After @(1) } "消えたものに気づく"
}

Invoke-TestCase "the-watch-reads-the-real-shapes-from-the-list" {
    $processes = @(
        [pscustomobject]@{ ProcessId = 11; ParentProcessId = 1; Name = "python.exe"; CommandLine = $script:RealServiceShapes[3].CommandLine },
        [pscustomobject]@{ ProcessId = 12; ParentProcessId = 1; Name = "node.exe"; CommandLine = $script:RealServiceShapes[5].CommandLine },
        [pscustomobject]@{ ProcessId = 13; ParentProcessId = 1; Name = "pwsh.exe"; CommandLine = "pwsh -NoProfile" }
    )
    Assert-Equal "11,12" (@(Get-RealServiceProcessId -Processes $processes) -join ",")
}

Invoke-TestCase "overrides-that-reach-other-processes-are-refused" {
    # 流す前の確認が、実物の形にも、他のシェルにも効くことを、偽の一覧で確かめる。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ service_process_pattern = "coral_chronicle|svc-mark"; service_process_names = @("python.exe", "pwsh.exe") } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $realShape = [pscustomobject]@{ ProcessId = 21; ParentProcessId = 1; Name = "python.exe"; CommandLine = $script:RealServiceShapes[3].CommandLine }
    $otherShell = [pscustomobject]@{ ProcessId = 22; ParentProcessId = 1; Name = "pwsh.exe"; CommandLine = "pwsh svc-mark" }
    Assert-Throws { Assert-OverridesReachOnlyDisposables -OverridesPath $overridesPath -Processes @($realShape) -OwnIds @() } "実物の形に当たれば流さない"
    Assert-Throws { Assert-OverridesReachOnlyDisposables -OverridesPath $overridesPath -Processes @($otherShell) -OwnIds @() } "他のシェルに当たれば流さない"
    Assert-OverridesReachOnlyDisposables -OverridesPath $overridesPath -Processes @($otherShell) -OwnIds @(22)
}

Invoke-TestCase "service-patterns-are-not-written-in-the-scripts" {
    # 差し替えを素通りして実のプロセスへ届かないように、パターンは設定からだけ読む。
    foreach ($relative in @("stop-services.ps1", "lib/stop.ps1")) {
        Assert-NotMatch (Get-Content -LiteralPath (Join-Path $script:ScriptsDir $relative) -Raw -Encoding UTF8) 'coral_chronicle|aibyss-nautilus-v2|irodori_server|lab_lounge\.run_loop' $relative
    }
}

# ─── 設定の外で動いているサービスを探す判定 ───────────────────

function New-FakeServiceProcess {
    <#
    .SYNOPSIS
        Win32_Process の代わりになる、偽のプロセスの行を作る。

    .PARAMETER Id
        プロセスの ID。

    .OUTPUTS
        PSCustomObject（ProcessId, ParentProcessId, Name, CommandLine）
    #>
    param([Parameter(Mandatory)][int]$Id)
    return [pscustomobject]@{ ProcessId = $Id; ParentProcessId = 1; Name = "python.exe"; CommandLine = "python svc-mark" }
}

$script:LeftoverArguments = @{ Pattern = "svc-mark"; Names = @("python.exe"); PollMs = 10 }

Invoke-TestCase "no-leftover-stops-nothing" {
    $failures = New-FailureList
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 5 `
        -ListProcesses { @() } -StopProcess { throw "止めない" }
    Assert-Equal "none" $outcome
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "parents-that-follow-their-child-are-not-stopped" {
    # 親は子の後を追って終わる。待っている間に消えたものを、設定の外で動いていたものとして止めない。
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $listCalls = [ref]0
    $stopCalled = [ref]$false
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 5 `
        -ListProcesses { $listCalls.Value++; if ($listCalls.Value -ge 3) { @() } else { $fakeRows } } `
        -StopProcess { $stopCalled.Value = $true }
    Assert-Equal "none" $outcome
    Assert-False $stopCalled.Value
    Assert-Equal 3 $listCalls.Value "消えるまで読み直す"
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "parents-get-time-to-follow-by-default" {
    # stop-services は待ち時間を渡さないので、既定に待ち時間がないと、後を追って終わるはずの uv の親を毎回
    # 「設定の外で動いていた」と言って止める。
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $listCalls = [ref]0
    $stopCalled = [ref]$false
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures `
        -ListProcesses { $listCalls.Value++; if ($listCalls.Value -ge 3) { @() } else { $fakeRows } } `
        -StopProcess { $stopCalled.Value = $true }
    Assert-Equal "none" $outcome
    Assert-False $stopCalled.Value
}

Invoke-TestCase "a-leftover-that-stays-is-stopped-and-confirmed" {
    $failures = New-FailureList
    $fakeRows = @((New-FakeServiceProcess -Id 7), (New-FakeServiceProcess -Id 8))
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 `
        -ListProcesses { $fakeRows | Where-Object { $_.ProcessId -notin $stoppedIds } } `
        -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId) }
    Assert-Equal "stopped" $outcome
    Assert-Equal "7,8" ($stoppedIds -join ",")
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "a-leftover-that-will-not-stop-is-a-failure" {
    # Stop-Process が成功しても、一覧から消えるまでは止まったと言わない。
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 -StopTimeoutSec 1 `
        -ListProcesses { $fakeRows } -StopProcess { }
    Assert-Equal "failed" $outcome
    Assert-Equal 1 $failures.Count
    Assert-Match $failures[0].Reason "python\.exe PID=7 を止められません"
}

Invoke-TestCase "a-stop-error-on-a-running-leftover-is-listed-with-the-reason" {
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 -StopTimeoutSec 1 `
        -ListProcesses { $fakeRows } -StopProcess { throw "access denied" }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "python\.exe PID=7 を止められません: access denied"
}

Invoke-TestCase "a-leftover-that-exited-on-its-own-is-not-a-failure" {
    # 親を止める前に、親が子の後を追って終わっていると、Stop-Process は失敗する。止める必要がないので失敗にしない。
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $stopCalled = [ref]$false
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 `
        -ListProcesses { if ($stopCalled.Value) { @() } else { $fakeRows } } `
        -StopProcess { $stopCalled.Value = $true; throw "Cannot find a process" }
    Assert-Equal "stopped" $outcome
    Assert-True $stopCalled.Value
    Assert-Equal 0 $failures.Count
}

Invoke-TestCase "a-listing-error-is-a-failure-and-stops-nothing" {
    # 一覧が読めないのに「停止完了」と言わない。
    $failures = New-FailureList
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 `
        -ListProcesses { throw "WMI が読めません" } -StopProcess { throw "止めない" }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "WMI が読めません"
}

Invoke-TestCase "a-listing-error-after-stopping-is-a-failure" {
    # 止まったかを確かめられないのに「停止」と言わない。
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $stopCalled = [ref]$false
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 0 `
        -ListProcesses { if ($stopCalled.Value) { throw "WMI が読めません" } else { $fakeRows } } `
        -StopProcess { $stopCalled.Value = $true }
    Assert-Equal "failed" $outcome
    Assert-Match $failures[0].Reason "WMI が読めません"
}

Invoke-TestCase "excluded-ids-are-not-leftovers" {
    $failures = New-FailureList
    $fakeRows = @(New-FakeServiceProcess -Id 7)
    $outcome = Stop-LeftoverServiceProcess @script:LeftoverArguments -Failures $failures -SettleSec 5 -ExcludeIds @(7) `
        -ListProcesses { $fakeRows } -StopProcess { throw "止めない" }
    Assert-Equal "none" $outcome
    Assert-Equal 0 $failures.Count
}

# ─── L2 の知らせ ──────────────────────────────────────────────

Invoke-TestCase "l2-notice-names-the-run-loop-and-says-nothing-otherwise" {
    $pattern = $script:DefaultConfig.L2ProcessPattern
    $names = $script:DefaultConfig.L2ProcessNames
    $rows = @(
        [pscustomobject]@{ ProcessId = 31; ParentProcessId = 1; Name = "python.exe"; CommandLine = '"C:\work\repos\aibyss-lab-lounge\.venv\Scripts\python.exe" -m lab_lounge.run_loop --wake-backend bg-continuous' },
        [pscustomobject]@{ ProcessId = 32; ParentProcessId = 31; Name = "python.exe"; CommandLine = '"C:\work\python\cpython-3.12\python.exe" -m lab_lounge.run_loop --wake-backend bg-continuous' },
        [pscustomobject]@{ ProcessId = 33; ParentProcessId = 1; Name = "pwsh.exe"; CommandLine = 'pwsh -Command Select-String lab_lounge.run_loop' }
    )
    $text = Write-L2RunLoopNotice -Processes $rows -Pattern $pattern -Names $names 6>&1 | Out-String
    Assert-Match $text "L2 の run_loop が動いています。aibyss stop では止まりません。L2 の窓で Ctrl\+C してください \(python\.exe PID=31, python\.exe PID=32\)"
    Assert-Equal "" ((Write-L2RunLoopNotice -Processes @($rows[2]) -Pattern $pattern -Names $names 6>&1 | Out-String).Trim()) "動いていなければ何も言わない"
}

# ─── 窓を閉じる対象 ───────────────────────────────────────────

Invoke-TestCase "window-pattern-matches-only-the-service-windows" {
    # 既定のパターンそのものを、本物のプロセスに触らず偽のプロセスの一覧で確かめる。
    # 配置を差し替えるので、手元の .env は読まない。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $pattern = (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath).WindowTitlePattern

    $processes = @(
        [pscustomobject]@{ Id = 1; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-dev" },
        [pscustomobject]@{ Id = 2; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-prod" },
        [pscustomobject]@{ Id = 3; ProcessName = "pwsh"; MainWindowTitle = "aibyss-v2-dev" },
        [pscustomobject]@{ Id = 4; ProcessName = "powershell"; MainWindowTitle = "aibyss-irodori-prod" },
        # bat の窓のタイトルは aibyss。stop を流している窓自身を閉じない。
        [pscustomobject]@{ Id = 5; ProcessName = "pwsh"; MainWindowTitle = "aibyss" },
        [pscustomobject]@{ Id = 6; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c3-dev" },
        [pscustomobject]@{ Id = 7; ProcessName = "pwsh"; MainWindowTitle = "memo aibyss-c2-dev" },
        [pscustomobject]@{ Id = 8; ProcessName = "pwsh"; MainWindowTitle = "" }
    )
    $found = @(Find-ServiceWindowProcess -Processes $processes -TitlePattern $pattern | ForEach-Object { $_.Id })
    Assert-Equal "1,2,3,4" ($found -join ",")
}

Invoke-TestCase "a-terminal-showing-a-service-tab-is-not-closed" {
    # Windows Terminal は前面のタブのタイトルを自分の窓のタイトルとして持つ。止めると他のタブごと閉じる。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $pattern = (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath).WindowTitlePattern

    $processes = @(
        [pscustomobject]@{ Id = 1; ProcessName = "WindowsTerminal"; MainWindowTitle = "aibyss-c2-dev" },
        [pscustomobject]@{ Id = 2; ProcessName = "conhost"; MainWindowTitle = "aibyss-v2-dev" },
        [pscustomobject]@{ Id = 3; ProcessName = "pwsh"; MainWindowTitle = "aibyss-c2-dev" }
    )
    $found = @(Find-ServiceWindowProcess -Processes $processes -TitlePattern $pattern | ForEach-Object { $_.Id })
    Assert-Equal "3" ($found -join ",")
}

function New-FakeWindowList {
    <#
    .SYNOPSIS
        Get-Process の代わりになる、偽の窓のプロセスの一覧を作る。

    .OUTPUTS
        PSCustomObject（Id, ProcessName, MainWindowTitle）の配列
    #>
    return @(
        [pscustomobject]@{ Id = 1; ProcessName = "pwsh"; MainWindowTitle = "aibyss-test-c2-dev" },
        [pscustomobject]@{ Id = 2; ProcessName = "pwsh"; MainWindowTitle = "aibyss-test-v2-dev" },
        [pscustomobject]@{ Id = 3; ProcessName = "pwsh"; MainWindowTitle = "memo" },
        [pscustomobject]@{ Id = 4; ProcessName = "WindowsTerminal"; MainWindowTitle = "aibyss-test-c2-dev" }
    )
}

Invoke-TestCase "close-service-window-stops-the-matching-windows-and-says-so" {
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $text = Close-ServiceWindow -Processes (New-FakeWindowList) -TitlePattern "^aibyss-test-" -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId) } 6>&1 | Out-String
    Assert-Equal "1,2" ($stoppedIds -join ",") "一致しない窓と Windows Terminal は止めない"
    Assert-Match $text "'aibyss-test-c2-dev' を閉じる \(PID=1\)"
    Assert-Match $text "'aibyss-test-v2-dev' を閉じる \(PID=2\)"
    Assert-NotMatch $text "memo"
}

Invoke-TestCase "close-service-window-keeps-the-window-running-the-stop" {
    # サービスの窓のプロンプトから流すと、窓の pwsh は自分か親になる。閉じると Redis の手順と結果の一覧へ進めない。
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $text = Close-ServiceWindow -Processes (New-FakeWindowList) -TitlePattern "^aibyss-test-" -ExcludeIds @(1, 99) -StopProcess { param($ProcessId) $stoppedIds.Add($ProcessId) } 6>&1 | Out-String
    Assert-Equal "2" ($stoppedIds -join ",")
    Assert-Match $text "'aibyss-test-c2-dev': 流している窓は閉じません"
    Assert-NotMatch $text "'aibyss-test-c2-dev' を閉じる"
}

Invoke-TestCase "close-service-window-carries-on-past-a-window-that-already-closed" {
    $stoppedIds = [System.Collections.Generic.List[int]]::new()
    $text = Close-ServiceWindow -Processes (New-FakeWindowList) -TitlePattern "^aibyss-test-" -StopProcess {
        param($ProcessId)
        if ($ProcessId -eq 1) { throw "Cannot find a process" }
        $stoppedIds.Add($ProcessId)
    } 6>&1 | Out-String
    Assert-Equal "2" ($stoppedIds -join ",") "次の窓へ進む"
    Assert-NotMatch $text "'aibyss-test-c2-dev' を閉じる"
    Assert-Match $text "'aibyss-test-v2-dev' を閉じる"
}

Invoke-TestCase "self-and-ancestors-are-found-through-the-parents" {
    $rows = @(
        [pscustomobject]@{ ProcessId = 10; ParentProcessId = 20; Name = "pwsh.exe"; CommandLine = "" },
        [pscustomobject]@{ ProcessId = 20; ParentProcessId = 30; Name = "cmd.exe"; CommandLine = "" },
        [pscustomobject]@{ ProcessId = 30; ParentProcessId = 40; Name = "pwsh.exe"; CommandLine = "" },
        [pscustomobject]@{ ProcessId = 99; ParentProcessId = 30; Name = "pwsh.exe"; CommandLine = "" },
        # 親の ID は使い回されることがあるので、輪になっても止まる。
        [pscustomobject]@{ ProcessId = 50; ParentProcessId = 51; Name = "pwsh.exe"; CommandLine = "" },
        [pscustomobject]@{ ProcessId = 51; ParentProcessId = 50; Name = "pwsh.exe"; CommandLine = "" },
        [pscustomobject]@{ ProcessId = 60; ParentProcessId = 0; Name = "pwsh.exe"; CommandLine = "" }
    )
    Assert-Equal "10,20,30,40" (@(Get-SelfAndAncestorProcessId -Processes $rows -ProcessId 10) -join ",") "兄弟は含めない"
    Assert-Equal "50,51" (@(Get-SelfAndAncestorProcessId -Processes $rows -ProcessId 50) -join ",")
    Assert-Equal "60" (@(Get-SelfAndAncestorProcessId -Processes $rows -ProcessId 60) -join ",") "PID 0 まではたどらない"
    # 一覧が読めなくても、自分だけは外す。
    Assert-Equal "70" (@(Get-SelfAndAncestorProcessId -Processes @() -ProcessId 70) -join ",")
}

Invoke-TestCase "stop-services-wires-the-window-step-to-the-real-stop-and-excludes-itself" {
    # 窓を本当に閉じる経路は、テストで窓を開かないと通らない。止める処理は使い捨てを本当に止めるテストと同じ変数なので、
    # 配線だけを構文で確かめる（渡す処理を差し替えても赤くならない穴を塞ぐ）。
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $script:ScriptsDir "stop-services.ps1"), [ref]$null, [ref]$errors)
    Assert-Equal 0 @($errors).Count
    $find = { param($commandName) $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq $commandName }, $true) }
    $close = @(& $find "Close-ServiceWindow")
    Assert-Equal 1 $close.Count
    Assert-Match $close[0].Extent.Text '-TitlePattern \$cfg\.WindowTitlePattern\b'
    Assert-Match $close[0].Extent.Text '-StopProcess \$stopProcess\b'
    Assert-Match $close[0].Extent.Text '-ExcludeIds \$selfAndParents\b'
    Assert-Match $close[0].Extent.Text '-Processes @\(Get-Process\b' "空の一覧を渡すと、窓を 1 つも閉じない"
    $sweep = @(& $find "Stop-LeftoverServiceProcess")
    Assert-Equal 1 $sweep.Count
    Assert-Match $sweep[0].Extent.Text '-ExcludeIds \$selfAndParents\b'
    Assert-Equal 1 @(& $find "Invoke-RedisStop").Count
    $self = @(& $find "Get-SelfAndAncestorProcessId")
    Assert-Equal 1 $self.Count
    Assert-Match $self[0].Extent.Text '-ProcessId \$PID\b' "外す窓をたどる起点は stop を流している自分"
    # 空の一覧を渡すと親をたどれず自分しか外れないので、bat や -File で流したときに流している窓の pwsh を閉じる。
    Assert-Match $self[0].Extent.Text '& \$listProcesses\b' "親をたどる一覧を渡す"
    # サービスが止まってから窓を閉じる。逆だと、子のサービスが生きたままシェルだけが消える。
    Assert-True ($sweep[0].Extent.StartOffset -lt $close[0].Extent.StartOffset) "サービスを探して止めてから窓を閉じる"
}

Invoke-TestCase "window-pattern-is-not-written-in-the-script" {
    # 差し替えを素通りして実の窓へ届かないように、パターンは設定からだけ読む。
    Assert-NotMatch (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "stop-services.ps1") -Raw -Encoding UTF8) 'c2\|v2\|irodori'
}

Invoke-TestCase "overrides-reach-the-config" {
    # 差し替えが届かないのに差し替えた項目として数えると、足りない項目の確認を通ったまま、既定の形の実の窓やサービスへ届く。
    # 写しの既定は一致しない値へ書き換えてあるので、stop 全体のテストでは気づけない。
    $sandbox = New-TestSandbox
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{
        repo_root               = $sandbox
        window_title_pattern    = "^aibyss-test-window$"
        service_process_pattern = "aibyss-test-service"
        service_process_names   = @("aibyss-test-service.exe")
        l2_process_pattern      = "aibyss-test-l2"
        l2_process_names        = @("aibyss-test-l2.exe")
    } | ConvertTo-Json | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $config = Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath
    Assert-Equal "^aibyss-test-window$" $config.WindowTitlePattern
    Assert-Equal "aibyss-test-service" $config.ServiceProcessPattern
    Assert-Equal "aibyss-test-service.exe" ($config.ServiceProcessNames -join ",")
    Assert-Equal "aibyss-test-l2" $config.L2ProcessPattern
    Assert-Equal "aibyss-test-l2.exe" ($config.L2ProcessNames -join ",")
}

Invoke-TestCase "missing-overrides-are-named" {
    $complete = New-StopFixture
    Assert-Equal 0 @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $complete.OverridesPath)).Count

    # ポートは ports か default_ports のどちらかで差し替えてあればよい（.env も偽の配置のものを読む）。
    $sandbox = New-TestSandbox
    $viaDefaults = Join-Path $sandbox "overrides.json"
    @{
        repo_root            = $sandbox
        window_title_pattern = "^aibyss-test$"
        service_process_pattern = "aibyss-test-no-such-process"
        ports                = @{ Redis = 20001; Voicevox = 20002; Irodori = 20003 }
        default_ports        = @{ C2Dev = 20004; C2Prod = 20005; V2 = 20006 }
    } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $viaDefaults -Encoding UTF8
    Assert-Equal 0 @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $viaDefaults)).Count

    foreach ($key in @("window_title_pattern", "service_process_pattern", "repo_root", "ports.Irodori", "ports.C2Prod")) {
        $fixture = New-StopFixture -Omit @($key)
        $missing = @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:StopCopyDir -OverridesPath $fixture.OverridesPath))
        Assert-True ($key -in $missing) "$key が足りないと分かる: $($missing -join ', ')"
    }

    $v2 = New-StopFixture -Omit @("ports.V2")
    $missing = @(Get-MissingStopOverride -Config (Get-SuiteConfig -ScriptsDir $script:StopCopyDir -OverridesPath $v2.OverridesPath))
    Assert-True ("ports.V2Dev" -in $missing)
    Assert-True ("ports.V2Prod" -in $missing)
}

# ─── stop-services.ps1 全体 ───────────────────────────────────

Invoke-TestCase "incomplete-overrides-change-nothing" {
    # 足りないまま流すと実のポートや窓へ届くので、何もせずに終わる。
    $child = Start-DisposableListener
    foreach ($key in @("window_title_pattern", "service_process_pattern", "repo_root", "ports.Irodori", "ports.Voicevox")) {
        $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port } -Omit @($key)
        $run = Invoke-StopServices -Fixture $fixture -Arguments @("-StopRedis")
        Assert-Equal 2 $run.ExitCode "$key $($run.Text)"
        Assert-Match $run.Text ([regex]::Escape($key))
        Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario).Count "docker へ進まない"
        Assert-False $child.Process.HasExited "プロセスを止めない: $key"
    }
}

Invoke-TestCase "all-stopped-exits-0-and-keeps-redis" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "C2 \(prod\) \(port $($fixture.Ports.C2Prod)\): 停止済み"
    Assert-Match $run.Text "C2 \(dev\) \(port $($fixture.Ports.C2Dev)\): 停止済み"
    Assert-Match $run.Text "V2 HUD \(port $($fixture.Ports.V2)\): 停止済み"
    Assert-Match $run.Text "irodori-TTS \(port $($fixture.Ports.Irodori)\): 停止済み"
    Assert-Match $run.Text '稼働継続'
    Assert-Match $run.Text '停止完了'
    Assert-NotMatch $run.Text '\[FAIL\]'
    Assert-NotMatch $run.Text '設定の外で動いていた'
    Assert-NotMatch $run.Text 'L2 の run_loop'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^(stop|compose)' }).Count
}

Invoke-TestCase "a-real-listener-is-really-stopped" {
    # Get-NetTCPConnection で持ち主を探し、Stop-Process で止め、接続で確かめる経路を本物で通す。
    $child = Start-DisposableListener
    $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port } -Services @($child)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "C2 \(dev\) \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
    Assert-False (Test-TcpPort -Port $child.Port -TimeoutMs 300)
}

Invoke-TestCase "a-program-that-is-not-a-suite-service-keeps-running" {
    # ポートが同じだけの別のプログラムを止めない。緑にもしない。
    foreach ($case in @(@{ Key = "C2Dev"; Label = "C2 \(dev\)" }, @{ Key = "V2"; Label = "V2 HUD" }, @{ Key = "Irodori"; Label = "irodori-TTS" })) {
        $other = Start-DisposableListener
        $fixture = New-StopFixture -Ports @{ $case.Key = $other.Port }
        $run = Invoke-StopServices -Fixture $fixture
        Assert-Equal 1 $run.ExitCode "$($case.Key) $($run.Text)"
        Assert-Match $run.Text "\[FAIL\] $($case.Label): port $($other.Port) は pwsh PID=$($other.Process.Id) が使っています。Suite のサービスではないので止めません"
        Assert-NotMatch $run.Text "$($case.Label) \(port $($other.Port), .*: 停止" "何も止めていないのに緑の行を出さない"
        Assert-NotMatch $run.Text '停止完了'
        Assert-False $other.Process.HasExited "別のプログラムは動いたまま: $($case.Key)"
        Assert-True (Test-TcpPort -Port $other.Port -TimeoutMs 300)
        $other.Process.Kill()
    }
}

Invoke-TestCase "a-matching-command-line-under-another-name-keeps-running" {
    # 名前でも絞る。検索語に同じ文字列を含むシェルを止めない。
    $other = Start-DisposableListener
    $fixture = New-StopFixture -Ports @{ C2Dev = $other.Port } -Services @($other)
    $overrides = Get-Content -LiteralPath $fixture.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides["service_process_names"] = @("python.exe")
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $fixture.OverridesPath -Encoding UTF8
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] C2 \(dev\): port $($other.Port) は pwsh PID=$($other.Process.Id) が使っています"
    Assert-False $other.Process.HasExited
}

Invoke-TestCase "closed-connections-on-the-port-do-not-get-in-the-way" {
    # サービスが先に閉じた接続は TIME_WAIT の行として一覧に残り、持ち主は PID 0 になる。待ち受けの行だけを
    # 選ばないと、Stop-Process が PID 0 で失敗して、動いているサービスを止められない。
    $child = Start-DisposableListener -ClosesConnections
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $client.ReceiveTimeout = 5000
        $client.Connect("127.0.0.1", $child.Port)
        # 相手が先に閉じたことを読んでから閉じる。TIME_WAIT は先に閉じた側に残る。
        Assert-Equal 0 $client.GetStream().Read([byte[]]::new(1), 0, 1)
    } finally {
        $client.Dispose()
    }

    $fixture = New-StopFixture -Ports @{ C2Dev = $child.Port } -Services @($child)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "C2 \(dev\) \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
}

Invoke-TestCase "v2-on-a-specific-nic-is-stopped" {
    # 127.0.0.1 では届かないので、接続先を V2_HUD_HOST に合わせないと「停止済み」と言ってしまう。
    $child = Start-DisposableListener -Address "127.0.0.2"
    $fixture = New-StopFixture -Ports @{ V2 = $child.Port } -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -Services @($child)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "V2 HUD \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
}

Invoke-TestCase "only-the-owner-on-the-address-is-stopped" {
    # V2 が特定の NIC で待ち受けているとき、同じポートの 127.0.0.1 のプログラムは V2 と関係がない。止めないし、
    # V2 の停止を失敗にもしない。
    $port = Get-FreeTcpPort
    $v2 = Start-DisposableListener -Address "127.0.0.2" -Port $port
    $bystander = Start-DisposableListener -Address "127.0.0.1" -Port $port
    $fixture = New-StopFixture -Ports @{ V2 = $port } -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -Services @($v2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($v2.Process.WaitForExit(5000)) "指定のアドレスの V2 は止まる"
    Assert-Match $run.Text "V2 HUD \(port $port, pwsh PID=$($v2.Process.Id)\): 停止"
    Assert-False $bystander.Process.HasExited "別のアドレスのプログラムは動いたまま"
    Assert-True (Test-TcpPort -Address "127.0.0.1" -Port $port -TimeoutMs 300)
    Assert-NotMatch $run.Text "PID=$($bystander.Process.Id)"
}

Invoke-TestCase "a-process-with-two-rows-on-the-port-is-named-once" {
    # 別のアドレスの行は持ち主の候補に入らない。止めるのも表示も 1 回で、緑で終わる。
    $child = Start-DisposableListener -AlsoAddress "127.0.0.2"
    $fixture = New-StopFixture -Ports @{ V2 = $child.Port } -Services @($child)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($child.Process.WaitForExit(5000)) "使い捨てのプロセスが止まる"
    Assert-Match $run.Text "V2 HUD \(port $($child.Port), pwsh PID=$($child.Process.Id)\): 停止"
    Assert-Match $run.Text '停止完了'
}

Invoke-TestCase "v2-of-both-modes-is-stopped" {
    $dev = Start-DisposableListener
    $prod = Start-DisposableListener
    $sandbox = New-StopFixture -Services @($dev, $prod)
    $overrides = Get-Content -LiteralPath $sandbox.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides.ports.Remove("V2")
    $overrides.ports["V2Dev"] = $dev.Port
    $overrides.ports["V2Prod"] = $prod.Port
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $sandbox.OverridesPath -Encoding UTF8
    $run = Invoke-StopServices -Fixture $sandbox
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($dev.Process.WaitForExit(5000)) "dev の V2"
    Assert-True ($prod.Process.WaitForExit(5000)) "prod の V2"
}

function Assert-LeftoverStopped {
    <#
    .SYNOPSIS
        設定の外で動いていた使い捨てが止まり、緑で終わったことを確かめる。

    .PARAMETER Run
        Invoke-StopServices の結果。

    .PARAMETER Child
        Start-DisposableListener の結果。
    #>
    param($Run, $Child)
    Assert-Equal 0 $Run.ExitCode $Run.Text
    Assert-True ($Child.Process.WaitForExit(5000)) "動いたままです: $($Run.Text)"
    Assert-False (Test-TcpPort -Port $Child.Port -TimeoutMs 300)
    Assert-Match $Run.Text "設定の外で動いていた pwsh\.exe PID=$($Child.Process.Id): 停止"
    Assert-Match $Run.Text '停止完了'
}

Invoke-TestCase "a-c2-left-behind-when-env-dev-is-moved-away-is-stopped" {
    # .env.dev を退避すると、dev の設定は .env の prod のポートへ読み替わり、dev のポートの C2 を誰も見ない。
    $devC2 = Start-DisposableListener
    $prodPort = New-ReservedTcpPort
    $fixture = New-StopFixture -DefaultPorts @{ C2Dev = $devC2.Port; C2Prod = $prodPort } -C2EnvLines @("C2_API_PORT=$prodPort") -Services @($devC2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Match $run.Text "C2 \(dev\) \(port $prodPort\): 停止済み"
    Assert-LeftoverStopped -Run $run -Child $devC2
}

Invoke-TestCase "a-v2-started-before-the-port-was-rewritten-is-stopped" {
    # 動作中に .env の V2_HUD_PORT を書き換えた。古いプロセスが残ると、次の start で V2 が 2 つになる。
    $oldV2 = Start-DisposableListener
    $newPort = New-ReservedTcpPort
    $fixture = New-StopFixture -DefaultPorts @{ V2 = $oldV2.Port } -V2EnvLines @("V2_HUD_PORT=$newPort") -Services @($oldV2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Match $run.Text "V2 HUD \(port $newPort\): 停止済み"
    Assert-LeftoverStopped -Run $run -Child $oldV2
}

Invoke-TestCase "a-v2-started-before-the-host-was-rewritten-is-stopped" {
    # V2_HUD_HOST を loopback から特定の NIC へ書き換えた。指定のアドレスへは繋がらないので、閉じて見える。
    $v2 = Start-DisposableListener
    $fixture = New-StopFixture -Ports @{ V2 = $v2.Port } -V2EnvLines @("V2_HUD_HOST=127.0.0.2") -Services @($v2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Match $run.Text "V2 HUD \(port $($v2.Port)\): 停止済み"
    Assert-LeftoverStopped -Run $run -Child $v2
}

Invoke-TestCase "a-v2-started-with-a-port-only-in-the-shell-is-stopped" {
    # 起動したシェルの V2_HUD_PORT だけで変えた。.env には書いていないので、別のシェルの stop にはポートが分からない。
    $v2 = Start-DisposableListener
    $fixture = New-StopFixture -Services @($v2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Match $run.Text "V2 HUD \(port $($fixture.Ports.V2)\): 停止済み"
    Assert-LeftoverStopped -Run $run -Child $v2
}

Invoke-TestCase "a-process-that-does-not-match-keeps-running-outside-the-settings" {
    $other = Start-DisposableListener
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-False $other.Process.HasExited "パターンに一致しないものは止めない"
    Assert-NotMatch $run.Text "PID=$($other.Process.Id)"
    $other.Process.Kill()
}

Invoke-TestCase "a-parent-follows-its-child-and-the-stop-stays-green" {
    # ポートの持ち主は連鎖の一番内側の子だけ。親は後を追って終わるので、失敗にならない。
    $chain = Start-DisposableChain
    $fixture = New-StopFixture -Ports @{ C2Dev = $chain.Port } -Services @($chain)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "C2 \(dev\) \(port $($chain.Port), pwsh PID=$($chain.Child.Id)\): 停止"
    Assert-True ($chain.Child.WaitForExit(5000)) "子"
    Assert-True ($chain.Parent.WaitForExit(5000)) "親"
}

Invoke-TestCase "a-whole-chain-outside-the-settings-is-stopped" {
    # どちらのポートも設定にない。親を止めただけでは子が残るので、一致したものを全部止める。
    $chain = Start-DisposableChain
    $fixture = New-StopFixture -Services @($chain)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-True ($chain.Child.WaitForExit(5000)) "子"
    Assert-True ($chain.Parent.WaitForExit(5000)) "親"
    Assert-Match $run.Text "設定の外で動いていた pwsh\.exe PID=$($chain.Child.Id): 停止"
    Assert-False (Test-TcpPort -Port $chain.Port -TimeoutMs 300)
}

Invoke-TestCase "a-running-l2-is-pointed-out-and-left-alone" {
    # stop は L2 を止めない。切り替えの前に止め忘れないように知らせる。終了コードは変えない。
    $l2 = Start-DisposableListener
    $fixture = New-StopFixture -L2Processes @($l2)
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "L2 の run_loop が動いています。aibyss stop では止まりません。L2 の窓で Ctrl\+C してください \(pwsh\.exe PID=$($l2.Process.Id)\)"
    Assert-Match $run.Text '停止完了'
    Assert-False $l2.Process.HasExited "L2 は動いたまま"
    $l2.Process.Kill()
}

Invoke-TestCase "an-unreadable-process-list-is-listed-and-the-stop-carries-on" {
    # WMI が読めなくても、最初で落ちずに Redis の手順まで進み、確かめられなかったことを赤い一覧で知らせる。
    # 写しの中で同じ名前の関数を定義して Get-CimInstance を隠す（PowerShell はコマンドレットより関数を先に探す）。
    $text = [System.IO.File]::ReadAllText($script:StopCopy.Script)
    $anchor = "Set-StrictMode -Version Latest"
    Assert-True $text.Contains($anchor) "写しの書き換えの対象が見つかりません"
    $hidden = Join-Path $script:StopCopyDir "stop-services-without-process-list.ps1"
    [System.IO.File]::WriteAllText($hidden, $text.Replace($anchor, "$anchor`nfunction Get-CimInstance { throw 'WMI が読めません' }"), [System.Text.UTF8Encoding]::new($false))
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -ScriptPath $hidden
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] 設定の外のサービス: プロセスの一覧を読めないので、.*WMI が読めません'
    Assert-Match $run.Text '稼働継続' "Redis の手順まで進む"
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "unreadable-port-is-listed-without-probing" {
    # ポートが分からなければ、既定のポートのプロセスを取り違えて止めない。
    $sandbox = New-StopFixture -Omit @("ports.V2") -V2EnvLines @("V2_HUD_PORT=not-a-port")
    $overrides = Get-Content -LiteralPath $sandbox.OverridesPath -Raw | ConvertFrom-Json -AsHashtable
    $overrides["default_ports"] = @{ V2 = New-ReservedTcpPort }
    $overrides | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $sandbox.OverridesPath -Encoding UTF8
    $run = Invoke-StopServices -Fixture $sandbox
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] V2: V2_HUD_PORT の値 'not-a-port' をポート番号として読めません"
    Assert-NotMatch $run.Text 'V2 HUD \(port'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "ipv6-host-is-listed" {
    # 接続で確かめられないので、動いているかが分からない。「停止済み」と言わない。
    $fixture = New-StopFixture -V2EnvLines @("V2_HUD_HOST=::1")
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] V2: .*IPv4 のアドレスを書いてください'
}

Invoke-TestCase "voicevox-running-is-stopped-by-docker" {
    $fixture = New-StopFixture
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 0 }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -eq "stop aibyss-voicevox" }).Count
}

Invoke-TestCase "voicevox-stop-failure-is-listed-and-not-reported-as-stopped" {
    $fixture = New-StopFixture
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 1; stderr = "error during stop" }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX: docker stop が失敗しました \(exit 1\)'
    Assert-NotMatch $run.Text 'VOICEVOX \(docker\): 停止'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "voicevox-port-still-open-after-docker-stop-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $rules = Get-StoppedDockerRule -Override @(
        @{ match = "^ps --filter"; stdout = "aibyss-voicevox`n" },
        @{ match = "^stop aibyss-voicevox$"; exit = 0 }
    )
    $run = Invoke-StopServices -Fixture $fixture -DockerRules $rules
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] VOICEVOX: .*port $port"
}

Invoke-TestCase "voicevox-container-not-running-is-not-a-failure" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止済み'
    Assert-Equal 0 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^stop' }).Count
}

Invoke-TestCase "voicevox-port-open-without-the-container-is-pointed-out" {
    # 別の経路で動かしている VOICEVOX は止めない。ただし「停止済み」とも言わない。
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $run = Invoke-StopServices -Fixture $fixture
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text "port $port は開いていますが、コンテナ aibyss-voicevox は動いていません"
    Assert-NotMatch $run.Text 'VOICEVOX \(docker\): 停止済み'
}

Invoke-TestCase "docker-ps-unreadable-is-listed" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^ps --filter"; exit = 1 }))
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] VOICEVOX: docker ps を読めません'
}

Invoke-TestCase "redis-stops-in-the-workspace-directory" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 0 })) -Arguments @("-StopRedis")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'Redis: 停止'
    $compose = @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker" | Where-Object { $_.joined -match '^compose' })
    Assert-Equal 1 $compose.Count
    Assert-Equal $script:StopCopy.WsDir $compose[0].cwd "compose ファイルのある場所で流す"
}

Invoke-TestCase "redis-stop-failure-is-listed-and-not-reported-as-stopped" {
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 1; stderr = "no such service: redis" })) -Arguments @("-StopRedis")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text '\[FAIL\] Redis: docker compose stop が失敗しました \(exit 1\)'
    Assert-NotMatch $run.Text 'Redis: 停止'
    Assert-NotMatch $run.Text '停止完了'
}

Invoke-TestCase "redis-port-still-open-after-compose-stop-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Redis = $port }
    $run = Invoke-StopServices -Fixture $fixture -DockerRules (Get-StoppedDockerRule -Override @(@{ match = "^compose stop redis$"; exit = 0 })) -Arguments @("-StopRedis")
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] Redis: .*port $port"
}

Invoke-TestCase "docker-down-with-closed-ports-is-not-a-failure" {
    # Docker Desktop が止まっていればコンテナも動いていない。止めるものがないので赤くしない。
    $fixture = New-StopFixture
    $run = Invoke-StopServices -Fixture $fixture -DockerRules @(@{ match = "^info"; exit = 1; stderr = "Cannot connect to the Docker daemon" }) -Arguments @("-StopRedis")
    Assert-Equal 0 $run.ExitCode $run.Text
    Assert-Match $run.Text 'VOICEVOX \(docker\): 停止済み'
    Assert-Match $run.Text 'Redis: 停止済み'
    Assert-Equal 1 @(Read-FakeToolCalls -Scenario $run.Scenario -Tool "docker").Count "docker info だけ"
}

Invoke-TestCase "docker-down-with-an-open-port-is-listed" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    $fixture = New-StopFixture -Ports @{ Voicevox = $port }
    $run = Invoke-StopServices -Fixture $fixture -DockerRules @(@{ match = "^info"; exit = 1 })
    Assert-Equal 1 $run.ExitCode $run.Text
    Assert-Match $run.Text "\[FAIL\] VOICEVOX: port $port は開いていますが"
}

Invoke-TestCase "real-windows-are-untouched" {
    # 最後に確かめる。ここまでのどのテストも、実のサービスの窓を閉じていない。
    $after = @(Get-Process -ErrorAction SilentlyContinue | ForEach-Object { $_.Id })
    foreach ($id in $script:RealWindowsBefore) {
        Assert-True ($id -in $after) "実の窓のプロセスが消えました: $id"
    }
}

Invoke-TestCase "real-services-are-untouched" {
    # 最後に確かめる。ここまでのどのテストも、実物の形のプロセスを止めていない。
    Assert-NoRealServiceLost -Before $script:RealServicesBefore -After @(Get-RealServiceProcessId)
}

Stop-DisposableListeners
Complete-TestFile -ResultPath $ResultPath
