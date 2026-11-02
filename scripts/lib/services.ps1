# ──────────────────────────────────────────────────────────────
# サービスを起動して確かめる手順の部品
# ──────────────────────────────────────────────────────────────
# start-services.ps1 の判定の本体。窓を開く処理は引数で受け取るので、テストでは窓を開かずに流せる。

function Write-DryRunLine {
    <#
    .SYNOPSIS
        -DryRun のとき、実際には行わない処理を表示する。

    .PARAMETER Message
        行うはずの処理。
    #>
    param([Parameter(Mandatory)][string]$Message)
    Write-Host "  [dry-run] $Message" -ForegroundColor Magenta
}

function Get-RunScriptName {
    <#
    .SYNOPSIS
        モードごとの run スクリプトの名前を返す。

    .PARAMETER Mode
        dev または prod。

    .OUTPUTS
        string
    #>
    param([Parameter(Mandatory)][ValidateSet("dev", "prod")][string]$Mode)

    if ($Mode -eq "dev") {
        return "run_dev.ps1"
    }
    return "run_prod.ps1"
}

function Get-ServiceWindowArgument {
    <#
    .SYNOPSIS
        サービスの窓を開く pwsh の引数を組み立てる。

    .DESCRIPTION
        -NoExit は、窓の中のエラーを読めるように終わっても閉じないため。

        -ExecutionPolicy Bypass は、別の窓の ExecutionPolicy が Restricted でも起動できるようにするため
        （その子プロセスだけに効き、システムの設定は変えない）。

        -EncodedCommand で渡す。
        WHY: Start-Process は引数を空白でつなぐだけで、-Command の文字列は窓の pwsh が読み直す。連続した空白が
        1 つに潰れ、' を含むパスは構文エラーになり、窓の中で落ちるだけで原因が見えない。Base64 には空白も
        記号も含まれないので、パスがそのまま届く。

    .PARAMETER WindowTitle
        窓のタイトル。stop-services.ps1 はこのタイトルで窓を見つける。

    .PARAMETER ScriptPath
        窓で実行するスクリプト。

    .OUTPUTS
        string の配列
    #>
    param(
        [Parameter(Mandatory)][string]$WindowTitle,
        [Parameter(Mandatory)][string]$ScriptPath
    )

    # WHY: PowerShell は ' だけでなく ’ なども引用符として読むので、' の置き換えだけでは足りない。
    $title = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($WindowTitle)
    $path = [System.Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($ScriptPath)
    $command = "`$Host.UI.RawUI.WindowTitle = '$title'; & '$path'"
    $encoded = [Convert]::ToBase64String([System.Text.Encoding]::Unicode.GetBytes($command))
    return @("-NoExit", "-ExecutionPolicy", "Bypass", "-EncodedCommand", $encoded)
}

function Get-ServiceStreamKeyProblem {
    <#
    .SYNOPSIS
        サービスの REDIS_STREAM_KEY が、そのモードの run スクリプトが拒否する値かを確かめ、説明を返す。

    .DESCRIPTION
        設定の素の値（Get-ServiceEnvValue）を見る。次の値は C2 と V2 の run スクリプトも起動せずに止まる。
          dev : 未設定、空、空白だけ、aibyss:events（未設定は既定の本番へ向く）
          prod: 設定されているのに空か空白だけ、aibyss:events-dev（未設定は既定の本番へ向くので通す）
        比べ方も run スクリプトと同じにする（大文字と小文字を区別しない）。独自のストリーム名は通す。

        WHY: 動いているプロセスとの照合は、期待の値を同じ設定から読むので、設定そのものの誤りを見つけられない。
        V2 の .env が dev の値のまま prod を起動すると、動いている dev の V2 と一致して「起動完了」と言う。V2 が
        止まっていれば run スクリプトが窓の中で拒否するので、動いているかどうかで判定が逆になる。

        もう一方のモードの設定とは比べない。
        WHY: V2 は .env と .env.dev の両方が dev の値でも dev として正しく動く。比べると、その dev を赤くする。

        そのモードの環境ファイルがなければ判定しない。
        WHY: 本当の原因は「起動に要るファイルがありません」のほう。ないファイルの行を直す案内は役に立たない。

    .PARAMETER ServiceDir
        サービスのリポジトリの場所。

    .PARAMETER Mode
        dev または prod。

    .OUTPUTS
        PSCustomObject（Reason, Detail）。問題がなければ $null
    #>
    param(
        [Parameter(Mandatory)][string]$ServiceDir,
        [Parameter(Mandatory)][ValidateSet("dev", "prod")][string]$Mode
    )

    $envFile = if ($Mode -eq "dev") { ".env.dev" } else { ".env" }
    if (-not (Test-Path -LiteralPath (Join-Path $ServiceDir $envFile))) {
        return $null
    }

    $value = Get-ServiceEnvValue -ServiceDir $ServiceDir -Mode $Mode -Name "REDIS_STREAM_KEY"
    $isBlank = [string]::IsNullOrWhiteSpace($value)
    $repo = Split-Path -Leaf $ServiceDir

    if ($Mode -eq "dev") {
        $reason = if ($null -eq $value) {
            "dev の REDIS_STREAM_KEY が未設定です。未設定は本番の aibyss:events を読みます"
        } elseif ($isBlank) {
            "dev の REDIS_STREAM_KEY が空です。どのイベントも届きません"
        } elseif ($value -eq "aibyss:events") {
            "dev の REDIS_STREAM_KEY が本番の aibyss:events です"
        }
        $fix = "$repo の .env.dev に REDIS_STREAM_KEY=aibyss:events-dev を書いてください"
    } else {
        $reason = if ($null -ne $value -and $isBlank) {
            "prod の REDIS_STREAM_KEY が空です。どのイベントも届きません"
        } elseif ($value -eq "aibyss:events-dev") {
            "prod の REDIS_STREAM_KEY が dev の aibyss:events-dev です。本番のイベントが届きません"
        }
        # WHY: .env に行がなければ、シェルに残った値がそのまま窓へ渡るので、.env を見ても直す行が見つからない。
        $fix = "$repo の .env を REDIS_STREAM_KEY=aibyss:events へ直してください。.env に行がなければ、シェルに残った値を外してください (Remove-Item Env:REDIS_STREAM_KEY)"
    }

    if (-not $reason) {
        return $null
    }
    return [pscustomobject]@{ Reason = "$reason。$(Get-RunScriptName -Mode $Mode) もこの値では起動しません"; Detail = @($fix) }
}

function Invoke-HttpServiceStep {
    <#
    .SYNOPSIS
        /health を持つサービス 1 つについて、スキップ・起動・失敗を判定する。

    .DESCRIPTION
        スキップしてよいのは /health が 200 で status が ok のときだけ。
        WHY: C2 は consumer が死んでも listen を続ける。ポートが開いているだけで「動いている」と
        扱うと、歴史書が記録していないのに起動完了と表示してしまう。

        ExpectedStream を渡すと、スキップの前と起動確認の後の両方で /health の stream と比べる。
        WHY: V2 は dev と prod で同じポートを使う。別のモードの V2 をスキップすると「起動完了」と言ったまま
        本番の字幕と bubble が出ない。

        listen 中で ok でないものは起動しない（ポートが塞がっていて、新しい窓では bind に失敗する）。

        RequiredPaths はポートより先に確かめる。
        WHY: .env.dev がないと dev のポートとストリームは .env の値へ読み替わるので、動いている prod のプロセスと
        一致する。先にポートを見ると、それを dev としてスキップし「起動完了」と言ってしまう。

    .PARAMETER Name
        サービス名（失敗の一覧に出る）。

    .PARAMETER Port
        サービスのポート。

    .PARAMETER Address
        接続先のアドレス。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER StartAction
        サービスを起動する処理（窓を開く）。

    .PARAMETER RequiredPaths
        起動に要るファイル。なければ窓を開かず失敗にする（run スクリプトは窓の中で落ちるだけで、
        ここからは上限まで待ってからでないと分からないため）。

    .PARAMETER WaitSec
        起動後に /health が ok になるまで待つ上限。

    .PARAMETER ConnectTimeoutMs
        ポートの確認で待つ上限。

    .PARAMETER ExpectedStream
        そのモードで読むはずのストリーム。イベントを読まないサービス（irodori）には渡さない。

    .PARAMETER ScriptLabel
        窓で開くスクリプトの相対名。-DryRun の表示に使う。

    .PARAMETER DryRun
        窓を開かず、判定だけを出す。

    .OUTPUTS
        PSCustomObject（Outcome, Health）。Outcome は running / started / would-start / failed。
        Health は最後に読んだ /health（読んでいなければ $null）
    #>
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][int]$Port,
        [string]$Address = "127.0.0.1",
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)][scriptblock]$StartAction,
        [string[]]$RequiredPaths = @(),
        [int]$WaitSec = 60,
        [int]$ConnectTimeoutMs = 1000,
        [string]$ExpectedStream = "",
        [string]$ScriptLabel = "",
        [switch]$DryRun
    )

    $baseUrl = "http://${Address}:$Port"
    $stopHint = "aibyss stop で止めてから流し直してください"
    # 200 でも、バスを読んでいないなら Suite としては動いていない。起動完了と言わない。
    $disabledReason = "/health が disabled です。REDIS_URL が空で、イベントを受け取っていません"

    $missing = @($RequiredPaths | Where-Object { -not (Test-Path -LiteralPath $_) })
    if ($missing.Count -gt 0) {
        Add-Failure -List $Failures -Name $Name -Reason "起動に要るファイルがありません: $($missing -join ', ')"
        return [pscustomobject]@{ Outcome = "failed"; Health = $null }
    }

    if (Test-TcpPort -Address $Address -Port $Port -TimeoutMs $ConnectTimeoutMs) {
        $health = Get-ServiceHealth -BaseUrl $baseUrl
        $streamProblem = if ($ExpectedStream) { Get-HealthStreamProblem -Health $health -ExpectedStream $ExpectedStream -Port $Port }
        if ($streamProblem) {
            Add-Failure -List $Failures -Name $Name -Reason $streamProblem -Detail @($stopHint)
            return [pscustomobject]@{ Outcome = "failed"; Health = $health }
        }
        if ($health.State -eq "ok") {
            Write-Host "  /health が 200 のためスキップ (port $Port)" -ForegroundColor Gray
            return [pscustomobject]@{ Outcome = "running"; Health = $health }
        }
        if ($health.State -eq "disabled") {
            Add-Failure -List $Failures -Name $Name -Reason $disabledReason
            return [pscustomobject]@{ Outcome = "failed"; Health = $health }
        }
        Add-Failure -List $Failures -Name $Name -Reason "port $Port は listen 中ですが /health が 200 ではありません ($(Format-HealthDetail -Health $health))" -Detail @("動いているプロセスを止めてから流し直してください (aibyss stop)")
        return [pscustomobject]@{ Outcome = "failed"; Health = $health }
    }

    if ($DryRun) {
        $opening = if ($ScriptLabel) { "$ScriptLabel を流して、" } else { "" }
        Write-DryRunLine "$Name の窓を開き、$opening/health が 200 になるまで最大 $WaitSec 秒待ちます (port $Port)"
        $note = @(Get-ExcludedPortNote -Port $Port)
        if ($note.Count -gt 0) {
            Add-Failure -List $Failures -Name $Name -Reason "起動しても bind できません" -Detail $note
            return [pscustomobject]@{ Outcome = "failed"; Health = $null }
        }
        return [pscustomobject]@{ Outcome = "would-start"; Health = $null }
    }

    try {
        $null = & $StartAction
    } catch {
        Add-Failure -List $Failures -Name $Name -Reason "起動の処理が失敗しました: $($_.Exception.Message)"
        return [pscustomobject]@{ Outcome = "failed"; Health = $null }
    }

    $health = Wait-ServiceHealth -BaseUrl $baseUrl -TimeoutSec $WaitSec
    if ($health.State -eq "disabled") {
        Add-Failure -List $Failures -Name $Name -Reason $disabledReason
        return [pscustomobject]@{ Outcome = "failed"; Health = $health }
    }
    if ($health.State -eq "ok") {
        $streamProblem = if ($ExpectedStream) { Get-HealthStreamProblem -Health $health -ExpectedStream $ExpectedStream -Port $Port }
        if ($streamProblem) {
            Add-Failure -List $Failures -Name $Name -Reason $streamProblem -Detail @($stopHint)
            return [pscustomobject]@{ Outcome = "failed"; Health = $health }
        }
        Write-Host "  $Name 起動確認 (port $Port, /health 200)" -ForegroundColor Green
        return [pscustomobject]@{ Outcome = "started"; Health = $health }
    }
    Add-Failure -List $Failures -Name $Name -Reason "$WaitSec 秒待っても /health が 200 になりません ($(Format-HealthDetail -Health $health))" -Detail @(Get-ExcludedPortNote -Port $Port)
    return [pscustomobject]@{ Outcome = "failed"; Health = $health }
}

function Invoke-VoicevoxStep {
    <#
    .SYNOPSIS
        VOICEVOX について、固定版の確認・起動・失敗を判定する。

    .DESCRIPTION
        版の確認をポートのスキップより前に置く。
        WHY: ポートが開いているだけでスキップすると、古い版のコンテナや別のプログラムが
        動いていても気づけない。調整済みの声が無言で変わるので、版が違えば失敗にする。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER DryRun
        docker の状態を変えず、判定だけを出す。

    .OUTPUTS
        running / started / would-start / failed のいずれか
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [switch]$DryRun
    )

    $port = $Config.Ports.Voicevox
    $baseUrl = "http://127.0.0.1:$port"
    $container = $Config.VoicevoxContainer
    $image = Get-DockerContainerImage -Name $container
    $recreateHint = "docker rm -f $container で消してから流し直してください"

    # WHY: 古いイメージのコンテナを docker start すると、古い版が黙って動き出す。起動より前に止める。
    if ($image -and $image -ne $Config.VoicevoxImage) {
        Add-Failure -List $Failures -Name "VOICEVOX" -Reason "コンテナ $container のイメージが固定版と違います ($image / 期待: $($Config.VoicevoxImage))" -Detail @($recreateHint)
        return "failed"
    }

    $outcome = "running"
    if (Test-TcpPort -Port $port -TimeoutMs $Config.ConnectTimeoutMs) {
        # listen 中で /version に答えないのは、起動の途中か、別のプログラムがポートを使っているとき。
        # -DryRun は判定だけなので待たない。
        $version = if ($DryRun) {
            Get-VoicevoxVersion -BaseUrl $baseUrl
        } else {
            Wait-VoicevoxVersion -BaseUrl $baseUrl -TimeoutSec $Config.WaitSec.Voicevox
        }
        if (-not $version) {
            Add-Failure -List $Failures -Name "VOICEVOX" -Reason "port $port は listen 中ですが /version に答えません"
            return "failed"
        }
    } else {
        # WHY: ホスト側を 15021 にするのは、既定の 50021 が Windows の除外レンジに入り bind できないため。
        #      コンテナ内は 50021 のまま。認証なしなので loopback だけで待ち受ける。
        $arguments = if ($image) {
            @("start", $container)
        } else {
            @("run", "-d", "--name", $container, "-p", "127.0.0.1:${port}:50021", $Config.VoicevoxImage)
        }

        if ($DryRun) {
            Write-DryRunLine "docker $($arguments -join ' ') を実行し、/version を最大 $($Config.WaitSec.Voicevox) 秒待ちます"
            $note = @(Get-ExcludedPortNote -Port $port)
            if ($note.Count -gt 0) {
                Add-Failure -List $Failures -Name "VOICEVOX" -Reason "起動しても bind できません" -Detail $note
                return "failed"
            }
            return "would-start"
        }

        $exitCode = Invoke-DockerStreaming -ArgumentList $arguments
        if ($exitCode -ne 0) {
            Add-Failure -List $Failures -Name "VOICEVOX" -Reason "docker $($arguments[0]) が失敗しました (exit $exitCode)" -Detail @(Get-ExcludedPortNote -Port $port)
            return "failed"
        }
        $version = Wait-VoicevoxVersion -BaseUrl $baseUrl -TimeoutSec $Config.WaitSec.Voicevox
        if (-not $version) {
            Add-Failure -List $Failures -Name "VOICEVOX" -Reason "$($Config.WaitSec.Voicevox) 秒待っても /version に答えません" -Detail @(Get-ExcludedPortNote -Port $port)
            return "failed"
        }
        $outcome = "started"
    }

    if ($version -ne $Config.VoicevoxVersion) {
        Add-Failure -List $Failures -Name "VOICEVOX" -Reason "動いている版が固定版と違います ($version / 期待: $($Config.VoicevoxVersion))" -Detail @($recreateHint)
        return "failed"
    }
    Write-Host "  VOICEVOX $version を確認 (port $port)" -ForegroundColor Green
    return $outcome
}

function Invoke-ExposureCheck {
    <#
    .SYNOPSIS
        認証のないサービスが loopback だけで待ち受けているかを確かめ、結果を失敗の一覧へ積む。

    .DESCRIPTION
        確かめること:
          1. 動いているはずのものは 127.0.0.1 へ繋がる
          2. LAN 側のアドレスへは繋がらない（接続を試す。設定ファイルの値は信じない）
          3. Docker の分は docker ps の Ports にも loopback 以外の公開がない

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER GuardedPorts
        loopback に絞るポートと名前（@{ 6379 = "Redis" } の形）。

    .PARAMETER RunningPorts
        動いているはずのポート。

    .PARAMETER DockerPorts
        Docker で公開しているポート。
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)][hashtable]$GuardedPorts,
        [int[]]$RunningPorts = @(),
        [int[]]$DockerPorts = @()
    )

    $countBefore = $Failures.Count

    foreach ($port in $RunningPorts) {
        if (-not (Test-TcpPort -Port $port -TimeoutMs $Config.ConnectTimeoutMs)) {
            Add-Failure -List $Failures -Name $GuardedPorts[$port] -Reason "127.0.0.1:$port へ接続できません"
        }
    }

    # WHY: if の結果は要素が 1 つだと配列でなくなるので、全体を @() で包む。
    $lanAddresses = @(if ($null -ne $Config.LanAddresses) { $Config.LanAddresses } else { Get-LocalLanAddress })
    # WHY: LAN へ接続を試していないのに「loopback のみ」と緑で言うと、アドレスの読み取りが壊れても気づけない。
    if ($lanAddresses.Count -eq 0) {
        Write-Host "  LAN の確認なし: LAN 側のアドレスが見つからないので、接続での確認を省きました" -ForegroundColor Yellow
    }
    $reachable = @(Get-ReachableLanTarget -Ports @($GuardedPorts.Keys) -Addresses $lanAddresses -TimeoutMs $Config.LanTimeoutMs)
    foreach ($target in $reachable) {
        Add-Failure -List $Failures -Name $GuardedPorts[$target.Port] -Reason "port $($target.Port) が LAN 側のアドレス ($($target.Address)) からも繋がります。認証がないので loopback だけで待ち受けてください"
    }

    if ($DockerPorts.Count -gt 0) {
        $docker = Get-DockerPublishExposure -Ports $DockerPorts
        if (-not $docker.Ok) {
            Add-Failure -List $Failures -Name "Docker" -Reason $docker.Reason
        }
        foreach ($item in $docker.Exposed) {
            Add-Failure -List $Failures -Name $GuardedPorts[$item.Port] -Reason "コンテナ $($item.Container) が port $($item.Port) を loopback 以外へ公開しています ($($item.Mapping))"
        }
    }

    if ($Failures.Count -eq $countBefore -and $lanAddresses.Count -gt 0) {
        Write-Host "  loopback のみを確認 (port $(@($GuardedPorts.Keys | Sort-Object) -join ', '))" -ForegroundColor Green
    }
}
