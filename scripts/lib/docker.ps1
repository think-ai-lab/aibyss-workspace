# ──────────────────────────────────────────────────────────────
# docker の状態と出力を読む部品
# ──────────────────────────────────────────────────────────────

function Test-DockerDaemon {
    <#
    .SYNOPSIS
        docker コマンドがあり、デーモンが応答するかを確かめる。

    .DESCRIPTION
        状態は変えない（docker info だけを流す）。

    .OUTPUTS
        PSCustomObject（Ok, Reason）
    #>
    $result = Invoke-NativeCapture -FilePath "docker" -ArgumentList @("info", "--format", "{{.ServerVersion}}") -TimeoutSec 20
    if (-not $result.Started) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker コマンドが見つかりません" }
    }
    if ($result.TimedOut) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker info が 20 秒以内に応答しません" }
    }
    if ($result.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker info が失敗しました (exit $($result.ExitCode))。Docker Desktop が起動していない可能性があります" }
    }
    return [pscustomobject]@{ Ok = $true; Reason = "" }
}

function Invoke-DockerStreaming {
    <#
    .SYNOPSIS
        docker を実行し、出力を流しながら終了コードを返す。

    .DESCRIPTION
        WHY: イメージの取得は数分かかることがあるので、まとめて受け取らず進み具合をそのまま見せる。

    .PARAMETER ArgumentList
        docker へ渡す引数。

    .PARAMETER WorkingDirectory
        作業ディレクトリ。docker compose は compose ファイルのある場所で流す。

    .OUTPUTS
        int（終了コード）
    #>
    param(
        [Parameter(Mandatory)][string[]]$ArgumentList,
        [string]$WorkingDirectory = ""
    )

    # WHY: 呼び出し元の Stop のままだと、docker が標準エラーへ書く進捗で止まる版の PowerShell がある。
    $ErrorActionPreference = "Continue"
    if ($WorkingDirectory) {
        Push-Location -LiteralPath $WorkingDirectory
    }
    try {
        & docker @ArgumentList 2>&1 | ForEach-Object { Write-Host "  $_" -ForegroundColor Gray }
        return $LASTEXITCODE
    } finally {
        if ($WorkingDirectory) {
            Pop-Location
        }
    }
}

function Get-DockerContainerImage {
    <#
    .SYNOPSIS
        指定の名前のコンテナ（停止中も含む）のイメージを返す。

    .PARAMETER Name
        コンテナ名。

    .OUTPUTS
        イメージ名。コンテナがなければ $null
    #>
    param([Parameter(Mandatory)][string]$Name)

    $filter = "name=^$Name$"
    $result = Invoke-NativeCapture -FilePath "docker" -ArgumentList @("ps", "-a", "--filter", $filter, "--format", "{{.Image}}") -TimeoutSec 20
    if (-not $result.Started -or $result.ExitCode -ne 0) {
        return $null
    }
    $image = ($result.StdOut -split "\r?\n" | Where-Object { $_.Trim() } | Select-Object -First 1)
    if ($image) {
        return $image.Trim()
    }
    return $null
}

function Test-LoopbackHostAddress {
    <#
    .SYNOPSIS
        docker の Ports 欄のアドレスが loopback かを返す。

    .PARAMETER Address
        アドレス（127.0.0.1, 0.0.0.0, [::], ::, [::1] など）。

    .OUTPUTS
        bool
    #>
    param([AllowEmptyString()][string]$Address = "")
    return ($Address -match '^127\.' -or $Address -match '^\[?::1\]?$')
}

function ConvertFrom-DockerPortsColumn {
    <#
    .SYNOPSIS
        docker ps の Ports 欄を、公開の組へ分解する。

    .DESCRIPTION
        例: 127.0.0.1:6379->6379/tcp, 0.0.0.0:6379->6379/tcp, [::]:6379->6379/tcp, :::6379->6379/tcp,
            0.0.0.0:8000-8010->8000-8010/tcp。公開していない 6379/tcp は返さない。

    .PARAMETER Ports
        Ports 欄の文字列。

    .OUTPUTS
        PSCustomObject（Address, StartPort, EndPort, Text）の配列
    #>
    param([AllowEmptyString()][string]$Ports = "")

    $mappings = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($entry in ($Ports -split ',\s*')) {
        if ($entry -match '^(?<address>.*):(?<start>\d+)(-(?<end>\d+))?->') {
            $startPort = [int]$Matches["start"]
            $endPort = if ($Matches["end"]) { [int]$Matches["end"] } else { $startPort }
            $mappings.Add([pscustomobject]@{ Address = $Matches["address"]; StartPort = $startPort; EndPort = $endPort; Text = $entry.Trim() })
        }
    }
    return $mappings.ToArray()
}

function Find-ExposedDockerPublish {
    <#
    .SYNOPSIS
        docker ps の出力から、指定のポートを loopback 以外へ公開しているものを探す。

    .PARAMETER PsText
        docker ps --format "{{.Names}}\t{{.Ports}}" の出力。

    .PARAMETER Ports
        確かめるホスト側のポート。

    .OUTPUTS
        PSCustomObject（Container, Port, Mapping）の配列
    #>
    param(
        [AllowEmptyString()][string]$PsText = "",
        [Parameter(Mandatory)][int[]]$Ports
    )

    $exposed = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($line in ($PsText -split "\r?\n")) {
        if (-not $line.Trim()) {
            continue
        }
        $columns = $line -split "`t", 2
        $portsColumn = if ($columns.Count -ge 2) { $columns[1] } else { "" }
        foreach ($mapping in (ConvertFrom-DockerPortsColumn -Ports $portsColumn)) {
            if (Test-LoopbackHostAddress -Address $mapping.Address) {
                continue
            }
            foreach ($port in $Ports) {
                if ($mapping.StartPort -le $port -and $port -le $mapping.EndPort) {
                    $exposed.Add([pscustomobject]@{ Container = $columns[0]; Port = $port; Mapping = $mapping.Text })
                }
            }
        }
    }
    return $exposed.ToArray()
}

function Get-DockerPublishExposure {
    <#
    .SYNOPSIS
        docker ps を読み、指定のポートを loopback 以外へ公開しているコンテナを返す。

    .PARAMETER Ports
        確かめるホスト側のポート。

    .OUTPUTS
        PSCustomObject（Ok, Reason, Exposed）
    #>
    param([Parameter(Mandatory)][int[]]$Ports)

    $result = Invoke-NativeCapture -FilePath "docker" -ArgumentList @("ps", "--format", "{{.Names}}\t{{.Ports}}") -TimeoutSec 20
    if (-not $result.Started -or $result.TimedOut -or $result.ExitCode -ne 0) {
        return [pscustomobject]@{ Ok = $false; Reason = "docker ps を読めません"; Exposed = @() }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ""; Exposed = @(Find-ExposedDockerPublish -PsText $result.StdOut -Ports $Ports) }
}
