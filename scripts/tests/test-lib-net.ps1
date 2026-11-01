# TCP 接続の判定と、除外レンジ・.env の読み取りのテスト。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
foreach ($lib in @("net", "ports", "config", "failures")) {
    . (Join-Path $script:ScriptsDir "lib/$lib.ps1")
}

Invoke-TestCase "tcp-open-port-connects" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port)
    Assert-True (Test-TcpPort -Port $port -TimeoutMs 500)
}

Invoke-TestCase "tcp-closed-port-is-false-within-timeout" {
    $port = Get-FreeTcpPort
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-False (Test-TcpPort -Port $port -TimeoutMs 200)
    Assert-True ($watch.ElapsedMilliseconds -lt 1500) "上限を超えて待っている: $($watch.ElapsedMilliseconds) ms"
}

Invoke-TestCase "tcp-listener-on-other-address-is-not-reachable" {
    $port = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $port -Address "127.0.0.2")
    Assert-False (Test-TcpPort -Address "127.0.0.1" -Port $port -TimeoutMs 200)
    Assert-True (Test-TcpPort -Address "127.0.0.2" -Port $port -TimeoutMs 500)
}

Invoke-TestCase "lan-target-finds-only-the-exposed-pair" {
    $exposed = Get-FreeTcpPort
    $local = Get-FreeTcpPort
    [void](Start-FakeTcpListener -Port $exposed -Address "127.0.0.2")
    [void](Start-FakeTcpListener -Port $local -Address "127.0.0.1")
    $found = @(Get-ReachableLanTarget -Ports @($exposed, $local) -Addresses @("127.0.0.2") -TimeoutMs 300)
    Assert-Equal 1 $found.Count
    Assert-Equal $exposed $found[0].Port
    Assert-Equal "127.0.0.2" $found[0].Address
}

Invoke-TestCase "lan-target-with-nothing-to-try-is-empty" {
    Assert-Equal 0 @(Get-ReachableLanTarget -Ports @(1) -Addresses @() -TimeoutMs 50).Count
    Assert-Equal 0 @(Get-ReachableLanTarget -Ports @() -Addresses @("127.0.0.2") -TimeoutMs 50).Count
}

Invoke-TestCase "lan-target-waits-once-for-many-closed-ports" {
    $ports = 1..6 | ForEach-Object { Get-FreeTcpPort }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Assert-Equal 0 @(Get-ReachableLanTarget -Ports $ports -Addresses @("127.0.0.2", "127.0.0.3") -TimeoutMs 200).Count
    Assert-True ($watch.ElapsedMilliseconds -lt 1500) "順番に待っている: $($watch.ElapsedMilliseconds) ms"
}

Invoke-TestCase "local-lan-addresses-exclude-loopback" {
    foreach ($address in @(Get-LocalLanAddress)) {
        Assert-NotMatch $address '^127\.' "loopback を含めない"
        Assert-NotMatch $address '^169\.254\.' "自動構成のアドレスを含めない"
    }
}

Invoke-TestCase "local-lan-addresses-match-another-source" {
    # 本番の LAN 露出の確認はこの関数だけに頼っている。常に空を返すように壊れると、確認を省いたまま緑になる。
    # 別の情報源が LAN のアドレスを持たない機械（NIC がない環境）では、何も確かめない。
    $others = @([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) | Where-Object {
        $_.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetwork -and -not $_.ToString().StartsWith("127.") -and -not $_.ToString().StartsWith("169.254.")
    } | ForEach-Object { $_.ToString() })
    if ($others.Count -gt 0) {
        $found = @(Get-LocalLanAddress)
        $common = @($others | Where-Object { $_ -in $found })
        # 実際のアドレスはテストのログに残さない。件数だけを出す。
        Assert-True ($common.Count -ge 1) "別の情報源の $($others.Count) 件のうち、Get-LocalLanAddress の $($found.Count) 件に含まれるものがありません"
    }
}

$netshSample = @"

プロトコル tcp ポート除外範囲

開始ポート    終了ポート
----------    --------
      5985        5985
     47001       47001
     49152       49251
     50000       50059     *

* - 管理されているポートの除外。

"@

Invoke-TestCase "excluded-range-finds-the-line-inside-a-range" {
    Assert-Equal "50000       50059     *" (Find-ExcludedPortRangeLine -Text $netshSample -Port 50021)
    Assert-Equal "49152       49251" (Find-ExcludedPortRangeLine -Text $netshSample -Port 49152)
    Assert-Equal "5985        5985" (Find-ExcludedPortRangeLine -Text $netshSample -Port 5985)
}

Invoke-TestCase "excluded-range-outside-is-null" {
    Assert-Equal $null (Find-ExcludedPortRangeLine -Text $netshSample -Port 15021)
    Assert-Equal $null (Find-ExcludedPortRangeLine -Text "" -Port 15021)
}

Invoke-TestCase "dotenv-reads-only-the-named-key-in-each-form" {
    $sandbox = New-TestSandbox
    $path = Join-Path $sandbox ".env"
    @(
        "# V2_HUD_HOST=ignored-comment",
        "PLAIN=value",
        "SPACED = spaced value",
        "COMMENTED=value # comment",
        'LITERAL=value#literal',
        'DOUBLE="quoted # kept" # comment',
        "SINGLE='single'",
        "export EXPORTED=exported",
        "EMPTY=",
        "TWICE=first",
        "TWICE=second"
    ) | Set-Content -LiteralPath $path -Encoding UTF8

    Assert-Equal "value" (Get-DotEnvValue -Path $path -Name "PLAIN")
    Assert-Equal "spaced value" (Get-DotEnvValue -Path $path -Name "SPACED")
    Assert-Equal "value" (Get-DotEnvValue -Path $path -Name "COMMENTED")
    Assert-Equal "value#literal" (Get-DotEnvValue -Path $path -Name "LITERAL")
    Assert-Equal "quoted # kept" (Get-DotEnvValue -Path $path -Name "DOUBLE")
    Assert-Equal "single" (Get-DotEnvValue -Path $path -Name "SINGLE")
    Assert-Equal "exported" (Get-DotEnvValue -Path $path -Name "EXPORTED")
    Assert-Equal "" (Get-DotEnvValue -Path $path -Name "EMPTY")
    Assert-Equal "second" (Get-DotEnvValue -Path $path -Name "TWICE")
    Assert-Equal $null (Get-DotEnvValue -Path $path -Name "V2_HUD_HOST")
    Assert-Equal $null (Get-DotEnvValue -Path (Join-Path $sandbox "missing") -Name "PLAIN")
}

Invoke-TestCase "v2-hud-host-follows-the-run-script-order" {
    $sandbox = New-TestSandbox
    $saved = $env:V2_HUD_HOST
    try {
        $env:V2_HUD_HOST = $null
        Assert-Equal "" (Get-V2HudHost -V2Dir $sandbox -Mode "dev")

        $env:V2_HUD_HOST = "192.0.2.1"
        Assert-Equal "192.0.2.1" (Get-V2HudHost -V2Dir $sandbox -Mode "dev") "ファイルになければ環境変数"

        Set-Content -LiteralPath (Join-Path $sandbox ".env") -Value "V2_HUD_HOST=0.0.0.0" -Encoding UTF8
        Assert-Equal "0.0.0.0" (Get-V2HudHost -V2Dir $sandbox -Mode "dev") ".env が環境変数に勝つ"

        Set-Content -LiteralPath (Join-Path $sandbox ".env.dev") -Value "V2_HUD_HOST=192.0.2.2" -Encoding UTF8
        Assert-Equal "192.0.2.2" (Get-V2HudHost -V2Dir $sandbox -Mode "dev") ".env.dev が最後に勝つ"
        Assert-Equal "0.0.0.0" (Get-V2HudHost -V2Dir $sandbox -Mode "prod") "prod は .env.dev を読まない"

        Set-Content -LiteralPath (Join-Path $sandbox ".env.dev") -Value "V2_HUD_HOST=" -Encoding UTF8
        Assert-Equal "" (Get-V2HudHost -V2Dir $sandbox -Mode "dev") "空は未指定と同じ"
    } finally {
        $env:V2_HUD_HOST = $saved
    }
}

Invoke-TestCase "service-env-value-follows-the-run-script-order" {
    $sandbox = New-TestSandbox
    $name = "AIBYSS_TEST_SERVICE_VALUE"
    try {
        $env:AIBYSS_TEST_SERVICE_VALUE = $null
        Assert-Equal $null (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "dev" -Name $name) "どこにもなければ null"

        $env:AIBYSS_TEST_SERVICE_VALUE = "from-process"
        Assert-Equal "from-process" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "dev" -Name $name)
        Assert-Equal "from-process" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "prod" -Name $name)

        Set-Content -LiteralPath (Join-Path $sandbox ".env") -Value "$name=from-env" -Encoding UTF8
        Assert-Equal "from-env" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "dev" -Name $name) ".env がプロセスの環境に勝つ"
        Assert-Equal "from-env" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "prod" -Name $name)

        Set-Content -LiteralPath (Join-Path $sandbox ".env.dev") -Value "$name=from-env-dev" -Encoding UTF8
        Assert-Equal "from-env-dev" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "dev" -Name $name) ".env.dev が最後に勝つ"
        Assert-Equal "from-env" (Get-ServiceEnvValue -ServiceDir $sandbox -Mode "prod" -Name $name) "prod は .env.dev を読まない"
    } finally {
        $env:AIBYSS_TEST_SERVICE_VALUE = $null
    }
}

Invoke-TestCase "service-stream-key-defaults-like-the-services" {
    $sandbox = New-TestSandbox
    $saved = $env:REDIS_STREAM_KEY
    try {
        $env:REDIS_STREAM_KEY = $null
        # C2 と V2 は、REDIS_STREAM_KEY がなければ本番のストリームを読む。
        Assert-Equal "aibyss:events" (Get-ServiceStreamKey -ServiceDir $sandbox -Mode "dev")
        Assert-Equal "aibyss:events" (Get-ServiceStreamKey -ServiceDir $sandbox -Mode "prod")

        Set-Content -LiteralPath (Join-Path $sandbox ".env") -Value "REDIS_STREAM_KEY=aibyss:events" -Encoding UTF8
        Set-Content -LiteralPath (Join-Path $sandbox ".env.dev") -Value "REDIS_STREAM_KEY=aibyss:events-dev" -Encoding UTF8
        Assert-Equal "aibyss:events-dev" (Get-ServiceStreamKey -ServiceDir $sandbox -Mode "dev")
        Assert-Equal "aibyss:events" (Get-ServiceStreamKey -ServiceDir $sandbox -Mode "prod")

        Set-Content -LiteralPath (Join-Path $sandbox ".env.dev") -Value "REDIS_STREAM_KEY=" -Encoding UTF8
        Assert-Equal "aibyss:events" (Get-ServiceStreamKey -ServiceDir $sandbox -Mode "dev") "空はなしと同じ"
    } finally {
        $env:REDIS_STREAM_KEY = $saved
    }
}

Invoke-TestCase "v2-probe-address-uses-loopback-unless-a-specific-nic" {
    Assert-Equal "127.0.0.1" (Get-V2ProbeAddress -HudHost "")
    Assert-Equal "127.0.0.1" (Get-V2ProbeAddress -HudHost "0.0.0.0")
    # V2 は localhost を 127.0.0.1 へ読み替えて待ち受ける（Node に任せると ::1 になることがあるため）ので、127.0.0.1 で届く。
    Assert-Equal "127.0.0.1" (Get-V2ProbeAddress -HudHost "localhost")
    Assert-Equal "192.0.2.1" (Get-V2ProbeAddress -HudHost "192.0.2.1")
}

Invoke-TestCase "v2-hud-host-counts-as-lan-only-when-it-leaves-the-machine" {
    # .env.example の既定値を書いただけで「LAN へ出すと決めた」扱いにしない。
    foreach ($value in @("", "127.0.0.1", "::1", "localhost", "LOCALHOST")) {
        Assert-False (Test-V2HudHostIsLan -HudHost $value) "[$value]"
    }
    foreach ($value in @("0.0.0.0", "::", "192.0.2.1", "hud.example")) {
        Assert-True (Test-V2HudHostIsLan -HudHost $value) "[$value]"
    }
}

Invoke-TestCase "v2-hud-host-ipv6-literal-is-recognized" {
    # :: は全 NIC の指定で、127.0.0.1 でも届くので使える。
    foreach ($value in @("::1", "[::1]", "fe80::1", "2001:db8::1")) {
        Assert-True (Test-V2HudHostIsIpv6Literal -HudHost $value) "[$value]"
    }
    foreach ($value in @("", "::", "0.0.0.0", "127.0.0.1", "192.0.2.1", "localhost", "hud.example")) {
        Assert-False (Test-V2HudHostIsIpv6Literal -HudHost $value) "[$value]"
    }
}

function New-ConfigFixture {
    <#
    .SYNOPSIS
        Get-SuiteConfig が読む偽のリポジトリの配置を作る。

    .DESCRIPTION
        WHY: ポートは各サービスの .env からも読むので、配置を差し替えないと手元の実の .env を読んでしまう。

    .PARAMETER C2Env
        C2 の .env の行。

    .PARAMETER C2EnvDev
        C2 の .env.dev の行。

    .PARAMETER V2Env
        V2 の .env の行。

    .PARAMETER V2EnvDev
        V2 の .env.dev の行。

    .PARAMETER Ports
        overrides の ports。

    .OUTPUTS
        Get-SuiteConfig の結果
    #>
    param(
        [string[]]$C2Env = @(),
        [string[]]$C2EnvDev = @(),
        [string[]]$V2Env = @(),
        [string[]]$V2EnvDev = @(),
        [hashtable]$Ports = @{}
    )

    $sandbox = New-TestSandbox
    $files = @(
        @{ Repo = "aibyss-coral-chronicle"; Name = ".env"; Lines = $C2Env },
        @{ Repo = "aibyss-coral-chronicle"; Name = ".env.dev"; Lines = $C2EnvDev },
        @{ Repo = "aibyss-nautilus-v2"; Name = ".env"; Lines = $V2Env },
        @{ Repo = "aibyss-nautilus-v2"; Name = ".env.dev"; Lines = $V2EnvDev }
    )
    foreach ($file in $files) {
        $directory = Join-Path $sandbox $file.Repo
        New-Item -ItemType Directory -Force -Path $directory | Out-Null
        if ($file.Lines.Count -gt 0) {
            Set-Content -LiteralPath (Join-Path $directory $file.Name) -Value $file.Lines -Encoding UTF8
        }
    }
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox; ports = $Ports } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    return Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath
}

Invoke-TestCase "config-defaults-match-the-suite" {
    $savedC2 = $env:C2_API_PORT
    $savedV2 = $env:V2_HUD_PORT
    try {
        $env:C2_API_PORT = $null
        $env:V2_HUD_PORT = $null
        $config = New-ConfigFixture
        Assert-Equal 6379 $config.Ports.Redis
        Assert-Equal 15021 $config.Ports.Voicevox
        Assert-Equal 8100 $config.Ports.C2Prod
        Assert-Equal 8101 $config.Ports.C2Dev
        Assert-Equal 3200 $config.Ports.V2Dev
        Assert-Equal 3200 $config.Ports.V2Prod
        Assert-Equal 18080 $config.Ports.Irodori
        Assert-Equal 0 @($config.PortProblems).Count
        Assert-Equal "voicevox/voicevox_engine:cpu-0.26.0" $config.VoicevoxImage
        Assert-Equal "0.26.0" $config.VoicevoxVersion
    } finally {
        $env:C2_API_PORT = $savedC2
        $env:V2_HUD_PORT = $savedV2
    }
}

Invoke-TestCase "config-reads-the-ports-each-mode-uses" {
    $config = New-ConfigFixture -C2Env @("C2_API_PORT=18100") -C2EnvDev @("C2_API_PORT=18101") -V2Env @("V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_PORT=13201")
    Assert-Equal 18100 $config.Ports.C2Prod
    Assert-Equal 18101 $config.Ports.C2Dev
    Assert-Equal 13200 $config.Ports.V2Prod
    Assert-Equal 13201 $config.Ports.V2Dev
    Assert-Equal 0 @($config.PortProblems).Count
}

Invoke-TestCase "config-dev-falls-back-to-env-like-the-run-scripts" {
    # run_dev.ps1 は .env の上に .env.dev を重ねるので、.env.dev になければ .env の値で動く。
    $config = New-ConfigFixture -C2Env @("C2_API_PORT=18100") -V2Env @("V2_HUD_PORT=13200")
    Assert-Equal 18100 $config.Ports.C2Dev
    Assert-Equal 13200 $config.Ports.V2Dev
}

Invoke-TestCase "config-overrides-win-over-the-service-settings" {
    # テストが実ポートへ行かないように、差し替えを最優先にする。読めない値があっても問題にしない。
    $config = New-ConfigFixture -C2Env @("C2_API_PORT=not-a-port") -V2Env @("V2_HUD_PORT=13200") -Ports @{ C2Prod = 20001; C2Dev = 20002; V2 = 20003 }
    Assert-Equal 20001 $config.Ports.C2Prod
    Assert-Equal 20002 $config.Ports.C2Dev
    Assert-Equal 20003 $config.Ports.V2Dev "V2 は dev と prod の両方を差し替える"
    Assert-Equal 20003 $config.Ports.V2Prod
    Assert-Equal 0 @($config.PortProblems).Count

    $each = New-ConfigFixture -Ports @{ V2Dev = 20004; V2Prod = 20005 }
    Assert-Equal 20004 $each.Ports.V2Dev
    Assert-Equal 20005 $each.Ports.V2Prod
}

Invoke-TestCase "config-default-ports-can-be-replaced-for-tests" {
    # .env に値がなければ default_ports、あれば .env。ports は .env より強い。
    $sandbox = New-TestSandbox
    $v2Dir = Join-Path $sandbox "aibyss-nautilus-v2"
    New-Item -ItemType Directory -Force -Path $v2Dir | Out-Null
    Set-Content -LiteralPath (Join-Path $v2Dir ".env") -Value "V2_HUD_PORT=13200" -Encoding UTF8
    $overridesPath = Join-Path $sandbox "overrides.json"
    @{ repo_root = $sandbox; default_ports = @{ C2Dev = 20011; C2Prod = 20012; V2 = 20013 } } | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    $config = Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath
    Assert-Equal 20011 $config.Ports.C2Dev
    Assert-Equal 20012 $config.Ports.C2Prod
    Assert-Equal 13200 $config.Ports.V2Dev ".env が default_ports に勝つ"
    Assert-Equal 13200 $config.Ports.V2Prod

    '{"default_ports":{"Reddis":1}}' | Set-Content -LiteralPath $overridesPath -Encoding UTF8
    Assert-Throws { Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $overridesPath } "綴りの誤りを通さない"
}

Invoke-TestCase "config-unreadable-port-is-a-readable-problem" {
    foreach ($value in @("abc", "0", "65536", "-1", "80 80", "3200x")) {
        $config = New-ConfigFixture -V2Env @("V2_HUD_PORT=$value")
        Assert-Equal $null $config.Ports.V2Prod "既定のポートへ黙って向けない: $value"
        $problems = @($config.PortProblems | Where-Object { $_.Key -eq "V2Prod" })
        Assert-Equal 1 $problems.Count $value
        Assert-Equal "V2" $problems[0].Service
        Assert-Match $problems[0].Reason 'V2_HUD_PORT'
        Assert-Match $problems[0].Reason ([regex]::Escape($value))
        Assert-Match $problems[0].Reason '1 から 65535'
    }
}

Invoke-TestCase "config-empty-port-means-the-default" {
    # C2 の run スクリプトと同じく、空は未指定として扱う。
    $config = New-ConfigFixture -C2Env @("C2_API_PORT=") -C2EnvDev @("C2_API_PORT=  ") -V2Env @("V2_HUD_PORT=")
    Assert-Equal 8100 $config.Ports.C2Prod
    Assert-Equal 8101 $config.Ports.C2Dev
    Assert-Equal 3200 $config.Ports.V2Prod
    Assert-Equal 0 @($config.PortProblems).Count
}

Invoke-TestCase "v2-endpoint-uses-the-host-and-port-of-the-mode" {
    $config = New-ConfigFixture -V2Env @("V2_HUD_HOST=192.0.2.5", "V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=13201")
    $prod = Get-V2Endpoint -Config $config -Mode "prod"
    Assert-Equal "192.0.2.5" $prod.Address
    Assert-Equal 13200 $prod.Port
    Assert-Equal "http://192.0.2.5:13200" $prod.Url
    $dev = Get-V2Endpoint -Config $config -Mode "dev"
    Assert-Equal "0.0.0.0" $dev.HudHost
    Assert-Equal "127.0.0.1" $dev.Address
    Assert-Equal 13201 $dev.Port
    Assert-Equal "http://127.0.0.1:13201" $dev.Url
    Assert-Equal $null $dev.HostProblem
}

Invoke-TestCase "v2-endpoint-candidates-list-dev-first-without-duplicates" {
    $differ = @(Get-V2EndpointCandidate -Config (New-ConfigFixture -V2Env @("V2_HUD_HOST=192.0.2.5", "V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_HOST=127.0.0.1", "V2_HUD_PORT=13201")))
    Assert-Equal 2 $differ.Count
    Assert-Equal "http://127.0.0.1:13201" $differ[0].Url
    Assert-Equal "http://192.0.2.5:13200" $differ[1].Url
    Assert-False $differ[0].IsLan
    Assert-True $differ[1].IsLan

    # 0.0.0.0 と 127.0.0.1 は同じ接続先。どちらかが LAN へ出す指定なら、OBS の確認の対象にする。
    $same = @(Get-V2EndpointCandidate -Config (New-ConfigFixture -V2Env @("V2_HUD_HOST=0.0.0.0", "V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_HOST=127.0.0.1")))
    Assert-Equal 1 $same.Count
    Assert-Equal "http://127.0.0.1:13200" $same[0].Url
    Assert-True $same[0].IsLan
}

Invoke-TestCase "v2-endpoint-candidates-skip-what-cannot-be-probed" {
    $candidates = @(Get-V2EndpointCandidate -Config (New-ConfigFixture -V2Env @("V2_HUD_HOST=::1", "V2_HUD_PORT=13200") -V2EnvDev @("V2_HUD_HOST=127.0.0.1")))
    Assert-Equal 1 $candidates.Count
    Assert-Equal "dev" $candidates[0].Mode

    $unreadable = @(Get-V2EndpointCandidate -Config (New-ConfigFixture -V2Env @("V2_HUD_PORT=not-a-port") -V2EnvDev @("V2_HUD_PORT=13201")))
    Assert-Equal 1 $unreadable.Count
    Assert-Equal 13201 $unreadable[0].Port
}

Invoke-TestCase "v2-endpoint-reports-an-ipv6-host" {
    $config = New-ConfigFixture -V2Env @("V2_HUD_HOST=::1")
    Assert-Match (Get-V2Endpoint -Config $config -Mode "prod").HostProblem 'IPv4 のアドレスを書いてください'
    Assert-Equal $null (Get-V2Endpoint -Config (New-ConfigFixture -V2Env @("V2_HUD_HOST=0.0.0.0")) -Mode "prod").HostProblem
}

Invoke-TestCase "config-rejects-an-unknown-override-key" {
    # 綴りを誤ったまま実ポートへ繋ぐ事故を防ぐ。
    $sandbox = New-TestSandbox
    $path = Join-Path $sandbox "bad-port.json"
    '{"ports":{"Reddis":1}}' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $path }
    '{"port":{"Redis":1}}' | Set-Content -LiteralPath $path -Encoding UTF8
    Assert-Throws { Get-SuiteConfig -ScriptsDir $script:ScriptsDir -OverridesPath $path }
}

Invoke-TestCase "failure-list-starts-empty-and-collects" {
    $list = New-FailureList
    Assert-Equal 0 $list.Count "空の一覧が null に化けない"
    Add-Failure -List $list -Name "Redis" -Reason "boom" -Detail @("line")
    Assert-Equal 1 $list.Count
    Assert-Equal "Redis" $list[0].Name
    Assert-Equal "line" $list[0].Detail[0]
}

Complete-TestFile -ResultPath $ResultPath
