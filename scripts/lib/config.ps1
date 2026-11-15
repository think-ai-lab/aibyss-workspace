# ──────────────────────────────────────────────────────────────
# ポートや配置など、スクリプト共通の設定を組み立てる部品
# ──────────────────────────────────────────────────────────────

function Get-SuiteConfig {
    <#
    .SYNOPSIS
        起動と状態確認で共通に使う設定を返す。

    .DESCRIPTION
        C2 と V2 のポートは、run スクリプトと同じく各サービスの C2_API_PORT, V2_HUD_PORT から読む。
        WHY: 3200 が Windows の除外レンジに入ったときなどに .env で変えると、サービスは新しいポートで
        動く。ここだけ固定のままだと、正常なサービスを起動の点検が赤くし、status は「停止」と言う。
        読めない値は既定のポートへ読み替えず、PortProblems に積む（別のサービスと取り違えないように）。
        そのポートは $null になる。

        OverridesPath に JSON を渡すと、ポートや配置を差し替えられる。
        WHY: 判定の流れをテストするとき、動いている実サービスへ接続しないようにするための口。
        通常の運用では指定しない。読めないキーは例外にする（綴りの誤りで実ポートへ繋がないように）。

        JSON のキー:
          repo_root           C2 / V2 / L2 のリポジトリが並ぶディレクトリ
          ports               Redis, Voicevox, C2Dev, C2Prod, V2（dev と prod の両方）, V2Dev, V2Prod, Irodori
                              （必要な分だけ）。各サービスの設定より優先する
          default_ports       ports と同じキー。各サービスの設定に値がないときに使う既定を差し替える
                              （設定から読むテストが、読み取りが壊れても実ポートへ行かないように）
          wait_sec            Voicevox, Irodori, C2, V2（必要な分だけ）
          lan_addresses       LAN 側のアドレスとして試すもの（省略時は NIC から読む）
          connect_timeout_ms  loopback への接続を待つ上限
          lan_timeout_ms      LAN 側への接続を待つ上限
          pwsh_command        サービスの窓を開くコマンド（pwsh がない状況を再現するため。
                              pwsh は起動時に自分の場所を PATH へ足すので、PATH からは外せない）
          window_title_pattern stop が閉じる窓のタイトルの正規表現（テストから実の窓へ届かないように）
          service_process_pattern stop が止めてよいプロセスのコマンドラインの正規表現（テストから実のサービスへ
                              届かないように）
          service_process_names stop が止めてよいプロセスの名前（python.exe など）
          l2_process_pattern  stop が動いていると知らせる L2 のコマンドラインの正規表現（止めない）
          l2_process_names    stop が動いていると知らせる L2 のプロセスの名前

    .PARAMETER ScriptsDir
        scripts ディレクトリの場所（呼び出し元の $PSScriptRoot）。

    .PARAMETER OverridesPath
        差し替えの JSON。

    .OUTPUTS
        PSCustomObject。Ports は Redis, Voicevox, C2Dev, C2Prod, V2Dev, V2Prod, Irodori。
        PortProblems は読めないポートの設定（Key, Service, Reason）の一覧。
        OverriddenKeys は差し替えた項目の名前（repo_root, window_title_pattern, service_process_pattern,
        service_process_names, ports.<キー>）の一覧
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptsDir,
        [string]$OverridesPath = ""
    )

    $wsDir = Split-Path -Parent $ScriptsDir
    $repoRoot = Split-Path -Parent $wsDir
    $ports = @{ Redis = 6379; Voicevox = 15021; C2Dev = 8101; C2Prod = 8100; V2Dev = 3200; V2Prod = 3200; Irodori = 18080 }
    $overriddenPorts = [System.Collections.Generic.HashSet[string]]::new()
    $overriddenKeys = [System.Collections.Generic.HashSet[string]]::new()
    # C2 は sqlite-vec や Embedding Deriver の初期化があり、irodori はモデルの読み込みがあるので長めに待つ。
    $waitSec = @{ Voicevox = 60; Irodori = 180; C2 = 90; V2 = 60 }
    $lanAddresses = $null
    $connectTimeoutMs = 1000
    $lanTimeoutMs = 500
    $pwshCommand = "pwsh"
    # start-services.ps1 が開く窓のタイトル（aibyss-c2-dev など）。bat の窓のタイトル aibyss には一致しない。
    $windowTitlePattern = "^aibyss-(c2|v2|irodori)-"
    # stop が止めてよいサービスのプロセスの形（lib/stop.ps1 の Test-SuiteServiceProcess）。C2 は uvicorn へ渡すアプリの
    # 名前、V2 は V2 のリポジトリから動かす src/server.ts、irodori-TTS はサイドカーのファイル名で見分ける。
    # WHY: V2 は src/server.ts で終わる形に絞る。テスト（src/__tests__/server.routes.test.ts など）を巻き込まないため。
    #      irodori は \b で test_irodori_server.py を外す。
    $serviceProcessPattern = '\bcoral_chronicle\.main:app\b|aibyss-nautilus-v2.*\bsrc[\\/]server\.ts["'']?\s*$|\birodori_server\.py\b'
    # WHY: コマンドラインだけで選ぶと、検索語にこの文字列を含むシェルやエディタ（pwsh, bash など）まで止めてしまう。
    #      サービスの連鎖に現れる名前だけに絞る。窓の pwsh と V2 の途中の cmd.exe は、子が終われば用が済むので含めない。
    $serviceProcessNames = @("python.exe", "uv.exe", "uvicorn.exe", "node.exe")
    # L2 は対話的に別の窓で動かすものなので止めない。動いていることだけを知らせる。
    $l2ProcessPattern = '\blab_lounge\.run_loop\b'
    $l2ProcessNames = @("python.exe")

    if ($OverridesPath) {
        $overrides = Get-Content -LiteralPath $OverridesPath -Raw | ConvertFrom-Json -AsHashtable
        foreach ($key in $overrides.Keys) {
            switch ($key) {
                "repo_root"          { $repoRoot = [string]$overrides[$key]; [void]$overriddenKeys.Add($key) }
                "lan_addresses"      { $lanAddresses = @($overrides[$key]) }
                "connect_timeout_ms" { $connectTimeoutMs = [int]$overrides[$key] }
                "lan_timeout_ms"     { $lanTimeoutMs = [int]$overrides[$key] }
                "pwsh_command"       { $pwshCommand = [string]$overrides[$key] }
                "window_title_pattern" { $windowTitlePattern = [string]$overrides[$key]; [void]$overriddenKeys.Add($key) }
                "service_process_pattern" { $serviceProcessPattern = [string]$overrides[$key]; [void]$overriddenKeys.Add($key) }
                "service_process_names" { $serviceProcessNames = @($overrides[$key]); [void]$overriddenKeys.Add($key) }
                "l2_process_pattern" { $l2ProcessPattern = [string]$overrides[$key] }
                "l2_process_names"   { $l2ProcessNames = @($overrides[$key]) }
                { $_ -in @("ports", "default_ports") } {
                    foreach ($name in $overrides[$key].Keys) {
                        # V2 は dev と prod の両方をまとめて差し替える略記。
                        foreach ($target in $(if ($name -eq "V2") { @("V2Dev", "V2Prod") } else { @($name) })) {
                            if (-not $ports.ContainsKey($target)) {
                                throw "overrides の $key に知らないキーがあります: $name"
                            }
                            $ports[$target] = [int]$overrides[$key][$name]
                            [void]$overriddenKeys.Add("ports.$target")
                            if ($key -eq "ports") {
                                [void]$overriddenPorts.Add($target)
                            }
                        }
                    }
                }
                "wait_sec" {
                    foreach ($name in $overrides[$key].Keys) {
                        if (-not $waitSec.ContainsKey($name)) {
                            throw "overrides の wait_sec に知らないキーがあります: $name"
                        }
                        $waitSec[$name] = [int]$overrides[$key][$name]
                    }
                }
                default { throw "overrides に知らないキーがあります: $key" }
            }
        }
    }

    $c2Dir = Join-Path $repoRoot "aibyss-coral-chronicle"
    $v2Dir = Join-Path $repoRoot "aibyss-nautilus-v2"

    $portProblems = [System.Collections.Generic.List[pscustomobject]]::new()
    $portSettings = @(
        @{ Key = "C2Dev"; Service = "C2"; Dir = $c2Dir; Mode = "dev"; Name = "C2_API_PORT" },
        @{ Key = "C2Prod"; Service = "C2"; Dir = $c2Dir; Mode = "prod"; Name = "C2_API_PORT" },
        @{ Key = "V2Dev"; Service = "V2"; Dir = $v2Dir; Mode = "dev"; Name = "V2_HUD_PORT" },
        @{ Key = "V2Prod"; Service = "V2"; Dir = $v2Dir; Mode = "prod"; Name = "V2_HUD_PORT" }
    )
    foreach ($setting in $portSettings) {
        if ($overriddenPorts.Contains($setting.Key)) {
            continue
        }
        $text = Get-ServiceEnvValue -ServiceDir $setting.Dir -Mode $setting.Mode -Name $setting.Name
        # 空は未指定と同じ（C2 と V2 の run スクリプトも空なら既定のポートで起動する）。
        if (-not $text -or -not $text.Trim()) {
            continue
        }
        $port = ConvertTo-PortNumber -Text $text
        $ports[$setting.Key] = $port
        if ($null -eq $port) {
            $portProblems.Add([pscustomobject]@{
                Key     = $setting.Key
                Service = $setting.Service
                Reason  = "$($setting.Name) の値 '$($text.Trim())' をポート番号として読めません ($($setting.Mode) の設定。1 から 65535 の整数を書いてください)"
            })
        }
    }

    return [pscustomobject]@{
        WsDir             = $wsDir
        RepoRoot          = $repoRoot
        C2Dir             = $c2Dir
        V2Dir             = $v2Dir
        L2Dir             = Join-Path $repoRoot "aibyss-lab-lounge"
        Ports             = $ports
        PortProblems      = $portProblems.ToArray()
        OverriddenKeys    = @($overriddenKeys)
        WindowTitlePattern = $windowTitlePattern
        ServiceProcessPattern = $serviceProcessPattern
        ServiceProcessNames = $serviceProcessNames
        L2ProcessPattern  = $l2ProcessPattern
        L2ProcessNames    = $l2ProcessNames
        WaitSec           = $waitSec
        LanAddresses      = $lanAddresses
        ConnectTimeoutMs  = $connectTimeoutMs
        LanTimeoutMs      = $lanTimeoutMs
        PwshCommand       = $pwshCommand
        RedisWaitSec      = 60
        VoicevoxContainer = "aibyss-voicevox"
        # 版を固定する。latest のままだと pull のたびに中身が変わり、直前の動作との差を追えない。
        VoicevoxImage     = "voicevox/voicevox_engine:cpu-0.26.0"
        VoicevoxVersion   = "0.26.0"
        Streams           = @("aibyss:events", "aibyss:events-dev")
    }
}

function ConvertTo-PortNumber {
    <#
    .SYNOPSIS
        文字列をポート番号へ読み替える。

    .PARAMETER Text
        読み替える文字列。

    .OUTPUTS
        int。ポート番号として読めなければ $null
    #>
    param([AllowEmptyString()][string]$Text = "")

    $number = 0
    $trimmed = $Text.Trim()
    if ($trimmed -match '^\d+$' -and [int]::TryParse($trimmed, [ref]$number) -and $number -ge 1 -and $number -le 65535) {
        return $number
    }
    return $null
}

function Get-DotEnvValue {
    <#
    .SYNOPSIS
        環境ファイル (.env) から 1 つのキーの値だけを読む。

    .DESCRIPTION
        WHY: 判定に要るのは V2_HUD_HOST などの限られた値だけなので、他の行（秘匿値）を
        環境変数にも画面にも出さない。書式は各リポの run スクリプトの dotenv パーサーに合わせる。

    .PARAMETER Path
        環境ファイルのパス。なければ $null を返す。

    .PARAMETER Name
        読むキー。

    .OUTPUTS
        値（空なら空文字）。キーがなければ $null。同じキーが複数あれば最後の行が勝つ。
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Name
    )

    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    $found = $null
    $pattern = '^\s*(export\s+)?' + [regex]::Escape($Name) + '\s*=(?<value>.*)$'
    foreach ($line in (Get-Content -LiteralPath $Path)) {
        if ($line -notmatch $pattern) {
            continue
        }
        $value = $Matches["value"].Trim()
        if ($value.Length -ge 2 -and ($value[0] -eq '"' -or $value[0] -eq "'")) {
            # クォートの中はそのまま。閉じクォートの外側はコメント扱いで捨てる。
            $closeIndex = $value.IndexOf($value[0], 1)
            if ($closeIndex -gt 0) {
                $found = $value.Substring(1, $closeIndex - 1)
                continue
            }
        }
        # クォートなしは、空白に続く # からをコメントとして捨てる（value#literal の # は残す）。
        $commentMatch = [regex]::Match($value, '\s#')
        if ($commentMatch.Success) {
            $value = $value.Substring(0, $commentMatch.Index).TrimEnd()
        }
        $found = $value
    }
    return $found
}

function Get-ServiceEnvValue {
    <#
    .SYNOPSIS
        サービスがそのモードで使う環境変数の値を、起動せずに読む。

    .DESCRIPTION
        C2 と V2 の run スクリプトと同じ優先順で読む。プロセスの環境変数より .env が勝ち、
        dev は .env.dev が最後に勝つ（prod は .env.dev を読まない）。
        WHY: 窓の中のサービスが実際に使う値と同じものを見ないと、動いているサービスとの比較が嘘になる。

    .PARAMETER ServiceDir
        サービスのリポジトリの場所。

    .PARAMETER Mode
        dev または prod。

    .PARAMETER Name
        読む環境変数の名前。

    .OUTPUTS
        値（空なら空文字）。どこにもなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$ServiceDir,
        [ValidateSet("dev", "prod")][string]$Mode = "dev",
        [Parameter(Mandatory)][string]$Name
    )

    $value = [Environment]::GetEnvironmentVariable($Name)
    $files = if ($Mode -eq "dev") { @(".env", ".env.dev") } else { @(".env") }
    foreach ($file in $files) {
        $fromFile = Get-DotEnvValue -Path (Join-Path $ServiceDir $file) -Name $Name
        if ($null -ne $fromFile) {
            $value = $fromFile
        }
    }
    return $value
}

function Get-ServiceStreamKey {
    <#
    .SYNOPSIS
        サービスがそのモードで読むはずのストリームの名前を返す。

    .DESCRIPTION
        なければ aibyss:events（C2 と V2 の既定と同じ）。

    .PARAMETER ServiceDir
        サービスのリポジトリの場所。

    .PARAMETER Mode
        dev または prod。

    .OUTPUTS
        string
    #>
    param(
        [Parameter(Mandatory)][string]$ServiceDir,
        [ValidateSet("dev", "prod")][string]$Mode = "dev"
    )

    $value = Get-ServiceEnvValue -ServiceDir $ServiceDir -Mode $Mode -Name "REDIS_STREAM_KEY"
    if ($value -and $value.Trim()) {
        return $value.Trim()
    }
    return "aibyss:events"
}

function Get-V2HudHost {
    <#
    .SYNOPSIS
        V2 が待ち受けるアドレスの指定（V2_HUD_HOST）を返す。

    .PARAMETER V2Dir
        V2 のリポジトリの場所。

    .PARAMETER Mode
        dev または prod。

    .OUTPUTS
        指定の値。未指定（空を含む）なら空文字
    #>
    param(
        [Parameter(Mandatory)][string]$V2Dir,
        [ValidateSet("dev", "prod")][string]$Mode = "dev"
    )

    $value = Get-ServiceEnvValue -ServiceDir $V2Dir -Mode $Mode -Name "V2_HUD_HOST"
    if ($value) {
        return $value.Trim()
    }
    return ""
}

function Get-V2Endpoint {
    <#
    .SYNOPSIS
        そのモードの V2 へ繋ぐときの接続先を返す。

    .DESCRIPTION
        起動、状態、スモークが同じ値を見るための入口。V2 のアドレスとポートはモードごとに違うことがある。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Mode
        dev または prod。

    .OUTPUTS
        PSCustomObject（Mode, HudHost, Address, Port, Url, IsLan, HostProblem）。
        ポートの設定が読めなければ Port と Url は $null。
        HostProblem は V2_HUD_HOST の値で接続を確かめられないときの説明（問題がなければ $null）
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [ValidateSet("dev", "prod")][string]$Mode = "dev"
    )

    $hudHost = Get-V2HudHost -V2Dir $Config.V2Dir -Mode $Mode
    $address = Get-V2ProbeAddress -HudHost $hudHost
    $port = if ($Mode -eq "dev") { $Config.Ports.V2Dev } else { $Config.Ports.V2Prod }
    return [pscustomobject]@{
        Mode    = $Mode
        HudHost = $hudHost
        Address = $address
        Port    = $port
        Url     = if ($null -ne $port) { "http://${address}:$port" } else { $null }
        IsLan   = Test-V2HudHostIsLan -HudHost $hudHost
        HostProblem = if (Test-V2HudHostIsIpv6Literal -HudHost $hudHost) {
            "V2_HUD_HOST に IPv6 のアドレスは使えません (接続の確認が IPv4 だけのため)。IPv4 のアドレスを書いてください"
        } else {
            $null
        }
    }
}

function Get-V2EndpointCandidate {
    <#
    .SYNOPSIS
        動いている V2 のモードが分からないときに試す接続先を、順に返す。

    .DESCRIPTION
        WHY: status と stop はモードを受け取らない。.env と .env.dev でアドレスやポートが違うと、片方だけを
        見たのでは、動いている V2 を「停止」と言う。dev, prod の順に並べ、同じ接続先は 1 つにまとめる。
        まとめたときの IsLan は、どちらかが LAN へ出す指定なら真にする（OBS の確認を見落とさないように）。
        接続を試せないもの（ポートが読めない、IPv6 のアドレス）は含めない。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .OUTPUTS
        Get-V2Endpoint の結果の配列
    #>
    param([Parameter(Mandatory)]$Config)

    $candidates = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($mode in @("dev", "prod")) {
        $endpoint = Get-V2Endpoint -Config $Config -Mode $mode
        if ($null -eq $endpoint.Port -or $endpoint.HostProblem) {
            continue
        }
        $same = @($candidates | Where-Object { $_.Url -eq $endpoint.Url })
        if ($same.Count -gt 0) {
            $same[0].IsLan = $same[0].IsLan -or $endpoint.IsLan
            continue
        }
        $candidates.Add($endpoint)
    }
    return $candidates.ToArray()
}

function Test-V2HudHostIsLan {
    <#
    .SYNOPSIS
        V2_HUD_HOST の指定が、V2 を LAN へ出す指定かを返す。

    .DESCRIPTION
        WHY: 値が書いてあるだけで「LAN へ出すと決めた」と扱うと、.env.example の既定値の 127.0.0.1 を
        書いただけで、V2 が LAN へ開いていても起動の確認を素通りし、OBS の案内も毎回出てしまう。

    .PARAMETER HudHost
        Get-V2HudHost の結果。

    .OUTPUTS
        bool。空、127.0.0.1, ::1, localhost は $false
    #>
    param([AllowEmptyString()][string]$HudHost = "")

    return ($HudHost -and $HudHost -notin @("127.0.0.1", "::1", "localhost"))
}

function Test-V2HudHostIsIpv6Literal {
    <#
    .SYNOPSIS
        V2_HUD_HOST の指定が、:: 以外の IPv6 のアドレスかを返す。

    .DESCRIPTION
        WHY: Test-TcpPort は IPv4 固定なので、IPv6 のアドレスだけで待ち受ける V2 へは繋げない。動いているのに
        「停止」と言い、窓をもう 1 つ開いて bind に失敗する。:: は全 NIC の指定で 127.0.0.1 でも届くので使える。

    .PARAMETER HudHost
        Get-V2HudHost の結果。

    .OUTPUTS
        bool
    #>
    param([AllowEmptyString()][string]$HudHost = "")

    if (-not $HudHost -or $HudHost -eq "::") {
        return $false
    }
    $parsed = $null
    return ([System.Net.IPAddress]::TryParse($HudHost, [ref]$parsed) -and $parsed.AddressFamily -eq [System.Net.Sockets.AddressFamily]::InterNetworkV6)
}

function Get-V2ProbeAddress {
    <#
    .SYNOPSIS
        V2 の /health を読むときの接続先アドレスを返す。

    .DESCRIPTION
        未指定や全 NIC（0.0.0.0 など）なら 127.0.0.1 で届く。localhost も、V2 が 127.0.0.1 へ読み替えて
        待ち受けるので 127.0.0.1 で届く。特定の NIC だけを指定しているときは 127.0.0.1 では届かないので、
        指定のアドレスへ接続する。

    .PARAMETER HudHost
        Get-V2HudHost の結果。

    .OUTPUTS
        string
    #>
    param([AllowEmptyString()][string]$HudHost = "")

    if (-not $HudHost -or $HudHost -in @("0.0.0.0", "::", "localhost")) {
        return "127.0.0.1"
    }
    return $HudHost
}
