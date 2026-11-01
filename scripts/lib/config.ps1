# ──────────────────────────────────────────────────────────────
# ポートや配置など、スクリプト共通の設定を組み立てる部品
# ──────────────────────────────────────────────────────────────

function Get-SuiteConfig {
    <#
    .SYNOPSIS
        起動と状態確認で共通に使う設定を返す。

    .DESCRIPTION
        OverridesPath に JSON を渡すと、ポートや配置を差し替えられる。
        WHY: 判定の流れをテストするとき、動いている実サービスへ接続しないようにするための口。
        通常の運用では指定しない。読めないキーは例外にする（綴りの誤りで実ポートへ繋がないように）。

        JSON のキー:
          repo_root           C2 / V2 / L2 のリポジトリが並ぶディレクトリ
          ports               Redis, Voicevox, C2Dev, C2Prod, V2, Irodori（必要な分だけ）
          wait_sec            Voicevox, Irodori, C2, V2（必要な分だけ）
          lan_addresses       LAN 側のアドレスとして試すもの（省略時は NIC から読む）
          connect_timeout_ms  loopback への接続を待つ上限
          lan_timeout_ms      LAN 側への接続を待つ上限
          pwsh_command        サービスの窓を開くコマンド（pwsh がない状況を再現するため。
                              pwsh は起動時に自分の場所を PATH へ足すので、PATH からは外せない）

    .PARAMETER ScriptsDir
        scripts ディレクトリの場所（呼び出し元の $PSScriptRoot）。

    .PARAMETER OverridesPath
        差し替えの JSON。

    .OUTPUTS
        PSCustomObject
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptsDir,
        [string]$OverridesPath = ""
    )

    $wsDir = Split-Path -Parent $ScriptsDir
    $repoRoot = Split-Path -Parent $wsDir
    $ports = @{ Redis = 6379; Voicevox = 15021; C2Dev = 8101; C2Prod = 8100; V2 = 3200; Irodori = 18080 }
    # C2 は sqlite-vec や Embedding Deriver の初期化があり、irodori はモデルの読み込みがあるので長めに待つ。
    $waitSec = @{ Voicevox = 60; Irodori = 180; C2 = 90; V2 = 60 }
    $lanAddresses = $null
    $connectTimeoutMs = 1000
    $lanTimeoutMs = 500
    $pwshCommand = "pwsh"

    if ($OverridesPath) {
        $overrides = Get-Content -LiteralPath $OverridesPath -Raw | ConvertFrom-Json -AsHashtable
        foreach ($key in $overrides.Keys) {
            switch ($key) {
                "repo_root"          { $repoRoot = [string]$overrides[$key] }
                "lan_addresses"      { $lanAddresses = @($overrides[$key]) }
                "connect_timeout_ms" { $connectTimeoutMs = [int]$overrides[$key] }
                "lan_timeout_ms"     { $lanTimeoutMs = [int]$overrides[$key] }
                "pwsh_command"       { $pwshCommand = [string]$overrides[$key] }
                "ports" {
                    foreach ($name in $overrides[$key].Keys) {
                        if (-not $ports.ContainsKey($name)) {
                            throw "overrides の ports に知らないキーがあります: $name"
                        }
                        $ports[$name] = [int]$overrides[$key][$name]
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

    return [pscustomobject]@{
        WsDir             = $wsDir
        RepoRoot          = $repoRoot
        C2Dir             = Join-Path $repoRoot "aibyss-coral-chronicle"
        V2Dir             = Join-Path $repoRoot "aibyss-nautilus-v2"
        L2Dir             = Join-Path $repoRoot "aibyss-lab-lounge"
        Ports             = $ports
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

function Get-V2ProbeAddress {
    <#
    .SYNOPSIS
        V2 の /health を読むときの接続先アドレスを返す。

    .DESCRIPTION
        未指定や全 NIC（0.0.0.0 など）なら 127.0.0.1 で届く。特定の NIC だけを指定しているときは
        127.0.0.1 では届かないので、指定のアドレスへ接続する。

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
