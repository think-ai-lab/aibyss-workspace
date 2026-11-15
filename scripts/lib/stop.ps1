# ──────────────────────────────────────────────────────────────
# サービスを止めて、本当に止まったかを確かめる部品
# ──────────────────────────────────────────────────────────────
# stop-services.ps1 の判定の本体。誰が待ち受けているかを探す処理、プロセスの一覧、止める処理は引数で受け取るので、
# テストでは本物のプロセスに触らずに流せる。

function Wait-TcpPortClosed {
    <#
    .SYNOPSIS
        ポートが閉じるのを接続で確かめながら待つ。

    .PARAMETER Address
        接続先のアドレス。

    .PARAMETER Port
        ポート。

    .PARAMETER TimeoutSec
        待つ上限。

    .PARAMETER ConnectTimeoutMs
        1 回の接続で待つ上限。

    .PARAMETER PollMs
        接続し直す間隔。

    .OUTPUTS
        bool（閉じたら $true）
    #>
    param(
        [string]$Address = "127.0.0.1",
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutSec = 5,
        [int]$ConnectTimeoutMs = 1000,
        [int]$PollMs = 200
    )

    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    do {
        if (-not (Test-TcpPort -Address $Address -Port $Port -TimeoutMs $ConnectTimeoutMs)) {
            return $true
        }
        Start-Sleep -Milliseconds $PollMs
    } while ((Get-Date) -lt $deadline)
    return $false
}

function Select-PortOwnerId {
    <#
    .SYNOPSIS
        ポートの一覧の行から、指定のアドレスで待ち受けているプロセスの PID を選ぶ。

    .DESCRIPTION
        相手のない行（RemotePort が 0）を待ち受けの行として扱い、bind だけの行は外す。
        WHY: State が Listen かどうかでは選ばない。listener の行の State が空のまま返る環境がある。

        LocalAddress が指定のアドレスか全 NIC（0.0.0.0, ::）の行だけを選ぶ。
        WHY: V2 が特定の NIC で待ち受けているとき、同じポートの別のアドレスのプログラムは V2 と関係がない。
        ポート番号だけで選ぶと、止めるか、関係のない行が V2 の停止を失敗にしてしまう。
        指定が名前（hud.example など）のときは、一覧の行と比べられないので絞らない。

    .PARAMETER Rows
        ポートの一覧の行（LocalAddress, RemotePort, State, OwningProcess を持つもの）。

    .PARAMETER Address
        接続で確かめたアドレス。

    .OUTPUTS
        PID の配列（同じ PID は 1 回だけ。見つからなければ空）
    #>
    param(
        [AllowEmptyCollection()][object[]]$Rows = @(),
        [string]$Address = ""
    )

    $parsed = $null
    $addresses = if ([System.Net.IPAddress]::TryParse($Address, [ref]$parsed)) { @($parsed.ToString(), "0.0.0.0", "::") } else { $null }
    return @(
        $Rows |
            Where-Object { $_.RemotePort -eq 0 -and "$($_.State)" -ne "Bound" } |
            Where-Object { $null -eq $addresses -or $_.LocalAddress -in $addresses } |
            ForEach-Object { [int]$_.OwningProcess } |
            Select-Object -Unique
    )
}

function Format-ProcessLabel {
    <#
    .SYNOPSIS
        表示用の「名前 PID=番号」を返す。

    .DESCRIPTION
        名前は止める前に読む。止めた後は読めない。

    .PARAMETER ProcessId
        プロセスの ID。

    .OUTPUTS
        string
    #>
    param([Parameter(Mandatory)][int]$ProcessId)

    $name = (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue)?.ProcessName
    return "$(if ($name) { $name } else { '(unknown)' }) PID=$ProcessId"
}

function Stop-ListeningService {
    <#
    .SYNOPSIS
        指定のポートで待ち受けているサービスを止め、ポートが閉じたことを確かめる。

    .DESCRIPTION
        生死は TCP 接続で判定する。閉じていれば停止済み。
        WHY: 一覧（Get-NetTCPConnection）が listener を返さないだけで「停止済み」と言うと、古い C2 や V2 が
        残ったまま次の起動へ進む。一覧は「誰を止めるか」を探すためだけに読む。見つからなければ読み直し、
        それでも見つからなければ失敗に積む。止めた後も、閉じるまでは止まったと言わない。

        持ち主は、Suite のサービスだと確かめてから止める。違えば止めずに失敗に積む。確かめられないときも止めない。
        WHY: ポートが同じだけの別のプログラムを強制終了しない（Docker がコンテナのポートを公開しているときの持ち主は
        Docker のバックエンドで、止めると公開中の Redis や VOICEVOX も巻き込む）。/health の形では判定しない。
        /health のない古いプロセスを止められなくなるため。

    .PARAMETER Label
        サービス名（表示と失敗の一覧に出る）。

    .PARAMETER Address
        接続先のアドレス。

    .PARAMETER Port
        サービスのポート。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER FindOwner
        ポートとアドレスを受け取り、待ち受けているプロセスの PID の配列を返す処理。

    .PARAMETER IsSuiteOwner
        PID を受け取り、そのプロセスが Suite のサービスなら真を返す処理。例外は確かめられなかったものとして扱う。

    .PARAMETER StopProcess
        PID を受け取り、そのプロセスを止める処理。失敗は例外で知らせる。

    .PARAMETER OwnerAttempts
        PID を探す回数の上限。

    .PARAMETER OwnerIntervalMs
        PID を探し直す間隔。

    .PARAMETER CloseTimeoutSec
        止めた後、ポートが閉じるのを待つ上限。

    .PARAMETER ConnectTimeoutMs
        1 回の接続で待つ上限。

    .OUTPUTS
        already-stopped / stopped / failed のいずれか
    #>
    param(
        [Parameter(Mandatory)][string]$Label,
        [string]$Address = "127.0.0.1",
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)][scriptblock]$FindOwner,
        [Parameter(Mandatory)][scriptblock]$IsSuiteOwner,
        [Parameter(Mandatory)][scriptblock]$StopProcess,
        [int]$OwnerAttempts = 20,
        [int]$OwnerIntervalMs = 150,
        [int]$CloseTimeoutSec = 5,
        [int]$ConnectTimeoutMs = 1000
    )

    if (-not (Test-TcpPort -Address $Address -Port $Port -TimeoutMs $ConnectTimeoutMs)) {
        Write-Host "  $Label (port $Port): 停止済み" -ForegroundColor Gray
        return "already-stopped"
    }

    $owners = @()
    for ($attempt = 1; $attempt -le $OwnerAttempts -and $owners.Count -eq 0; $attempt++) {
        $owners = @(& $FindOwner $Port $Address)
        if ($owners.Count -eq 0 -and $attempt -lt $OwnerAttempts) {
            Start-Sleep -Milliseconds $OwnerIntervalMs
        }
    }
    if ($owners.Count -eq 0) {
        Add-Failure -List $Failures -Name $Label -Reason "port $Port は開いていますが、待ち受けているプロセスを見つけられません" -Detail @("タスク マネージャーなどで止めてから流し直してください")
        return "failed"
    }

    $suiteOwners = [System.Collections.Generic.List[int]]::new()
    $foreignCount = 0
    foreach ($owner in $owners) {
        $isSuite = $false
        try {
            $isSuite = [bool](& $IsSuiteOwner $owner)
        } catch {
            # 読めないときも止めない。下の失敗に積む。
            $null = $_
        }
        if ($isSuite) {
            $suiteOwners.Add($owner)
            continue
        }
        $foreignCount++
        Add-Failure -List $Failures -Name $Label -Reason "port $Port は $(Format-ProcessLabel -ProcessId $owner) が使っています。Suite のサービスではないので止めません" -Detail @("別のプログラムなら、そのプログラムを止めるか別のポートへ移してから流し直してください。コマンドラインを読めないプロセスも同じ扱いです")
    }
    if ($suiteOwners.Count -eq 0) {
        return "failed"
    }

    # 表示用の名前は止める前に読む。止めた後は読めない。
    $names = @($suiteOwners | ForEach-Object { Format-ProcessLabel -ProcessId $_ })
    foreach ($owner in $suiteOwners) {
        try {
            & $StopProcess $owner
        } catch {
            Add-Failure -List $Failures -Name $Label -Reason "port $Port の PID $owner を止められません: $($_.Exception.Message)"
            return "failed"
        }
    }

    # 別のプログラムが残っているとポートは閉じないので、待たない。
    if ($foreignCount -gt 0) {
        Write-Host "  $Label (port $Port, $($names -join ', ')): 停止" -ForegroundColor Green
        return "failed"
    }

    if (Wait-TcpPortClosed -Address $Address -Port $Port -TimeoutSec $CloseTimeoutSec -ConnectTimeoutMs $ConnectTimeoutMs) {
        Write-Host "  $Label (port $Port, $($names -join ', ')): 停止" -ForegroundColor Green
        return "stopped"
    }
    Add-Failure -List $Failures -Name $Label -Reason "$($names -join ', ') を止めましたが、$CloseTimeoutSec 秒待っても port $Port が閉じません"
    return "failed"
}

function Write-DockerDownResult {
    <#
    .SYNOPSIS
        Docker が応答しないときの、コンテナのサービスの結果を積む。

    .DESCRIPTION
        WHY: デーモンが止まっていればコンテナも動いていないので、止めるものがない。Docker Desktop を
        閉じた後に流しても赤くしない。ポートが開いているときだけ、止められないものとして失敗に積む。

    .PARAMETER Label
        サービス名（失敗の一覧に出る）。

    .PARAMETER StoppedText
        止まっているときに表示する名前。

    .PARAMETER Port
        サービスのポート。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER DockerState
        Test-DockerDaemon の結果。
    #>
    param(
        [Parameter(Mandatory)][string]$Label,
        [Parameter(Mandatory)][string]$StoppedText,
        [Parameter(Mandatory)][int]$Port,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)]$DockerState
    )

    if (Test-TcpPort -Port $Port -TimeoutMs $Config.ConnectTimeoutMs) {
        Add-Failure -List $Failures -Name $Label -Reason "port $Port は開いていますが、docker で止められません ($($DockerState.Reason))"
        return
    }
    Write-Host "  ${StoppedText}: 停止済み (Docker が応答しません)" -ForegroundColor Gray
}

function Invoke-VoicevoxStop {
    <#
    .SYNOPSIS
        VOICEVOX のコンテナを止め、結果を失敗の一覧へ積む。

    .DESCRIPTION
        コンテナが動いていないのにポートが開いているときは、別の経路で動かしているものなので止めない。
        ただし「停止済み」とも言わず、黄色で知らせる。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER DockerState
        Test-DockerDaemon の結果。

    .PARAMETER CloseTimeoutSec
        止めた後、ポートが閉じるのを待つ上限。
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)]$DockerState,
        [int]$CloseTimeoutSec = 5
    )

    $port = $Config.Ports.Voicevox
    $container = $Config.VoicevoxContainer
    if (-not $DockerState.Ok) {
        Write-DockerDownResult -Label "VOICEVOX" -StoppedText "VOICEVOX (docker)" -Port $port -Config $Config -Failures $Failures -DockerState $DockerState
        return
    }

    $listing = Invoke-NativeCapture -FilePath "docker" -ArgumentList @("ps", "--filter", "name=^$container$", "--format", "{{.Names}}") -TimeoutSec 20
    if (-not $listing.Started -or $listing.TimedOut -or $listing.ExitCode -ne 0) {
        Add-Failure -List $Failures -Name "VOICEVOX" -Reason "docker ps を読めません"
        return
    }

    if (@($listing.StdOut -split "\r?\n" | Where-Object { $_.Trim() -eq $container }).Count -eq 0) {
        if (Test-TcpPort -Port $port -TimeoutMs $Config.ConnectTimeoutMs) {
            Write-Host "  VOICEVOX: port $port は開いていますが、コンテナ $container は動いていません。別の経路で動かしているものは止めません" -ForegroundColor Yellow
        } else {
            Write-Host "  VOICEVOX (docker): 停止済み" -ForegroundColor Gray
        }
        return
    }

    $exitCode = Invoke-DockerStreaming -ArgumentList @("stop", $container)
    if ($exitCode -ne 0) {
        Add-Failure -List $Failures -Name "VOICEVOX" -Reason "docker stop が失敗しました (exit $exitCode)"
        return
    }
    if (-not (Wait-TcpPortClosed -Port $port -TimeoutSec $CloseTimeoutSec -ConnectTimeoutMs $Config.ConnectTimeoutMs)) {
        Add-Failure -List $Failures -Name "VOICEVOX" -Reason "docker stop は成功しましたが、$CloseTimeoutSec 秒待っても port $port が閉じません"
        return
    }
    Write-Host "  VOICEVOX (docker): 停止" -ForegroundColor Green
}

function Invoke-RedisStop {
    <#
    .SYNOPSIS
        Redis のコンテナを止め、結果を失敗の一覧へ積む。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER DockerState
        Test-DockerDaemon の結果。

    .PARAMETER CloseTimeoutSec
        止めた後、ポートが閉じるのを待つ上限。
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)]$DockerState,
        [int]$CloseTimeoutSec = 5
    )

    $port = $Config.Ports.Redis
    if (-not $DockerState.Ok) {
        Write-DockerDownResult -Label "Redis" -StoppedText "Redis" -Port $port -Config $Config -Failures $Failures -DockerState $DockerState
        return
    }

    $exitCode = Invoke-DockerStreaming -ArgumentList @("compose", "stop", "redis") -WorkingDirectory $Config.WsDir
    if ($exitCode -ne 0) {
        Add-Failure -List $Failures -Name "Redis" -Reason "docker compose stop が失敗しました (exit $exitCode)"
        return
    }
    if (-not (Wait-TcpPortClosed -Port $port -TimeoutSec $CloseTimeoutSec -ConnectTimeoutMs $Config.ConnectTimeoutMs)) {
        Add-Failure -List $Failures -Name "Redis" -Reason "docker compose stop は成功しましたが、$CloseTimeoutSec 秒待っても port $port が閉じません"
        return
    }
    Write-Host "  Redis: 停止" -ForegroundColor Green
}

function Find-ServiceWindowProcess {
    <#
    .SYNOPSIS
        プロセスの一覧から、サービスの窓のものを選ぶ。

    .DESCRIPTION
        タイトルが一致しても、PowerShell のプロセスだけを選ぶ。
        WHY: Windows Terminal は前面のタブのタイトルを自分の窓のタイトルとして持つ。サービスのタブが前面の
        ときにタイトルだけで選ぶと WindowsTerminal.exe を止めることになり、run_loop や stop を流している
        シェルのタブごと閉じてしまう。Windows Terminal の中の pwsh は窓を持たないので選ばれず、タブは
        プロンプトのまま残る（閉じ忘れより、他のタブを巻き込むほうが害が大きい）。

    .PARAMETER Processes
        プロセスの一覧（Id, ProcessName, MainWindowTitle を持つもの）。

    .PARAMETER TitlePattern
        窓のタイトルの正規表現（Get-SuiteConfig の WindowTitlePattern）。

    .OUTPUTS
        一致したプロセスの配列
    #>
    param(
        [AllowEmptyCollection()][object[]]$Processes = @(),
        [Parameter(Mandatory)][string]$TitlePattern
    )

    return @($Processes | Where-Object { $_.MainWindowTitle -match $TitlePattern -and $_.ProcessName -in @("pwsh", "powershell") })
}

function Get-SelfAndAncestorProcessId {
    <#
    .SYNOPSIS
        指定のプロセスと、ParentProcessId でたどった親の ID を返す。

    .DESCRIPTION
        親の ID は使い回されることがあるので、別のプログラムの ID が混ざることがある。混ざっても、そのプロセスを
        止めないだけで害がない。輪になっても止まる。

    .PARAMETER Processes
        プロセスの一覧（ProcessId, ParentProcessId を持つもの。Win32_Process の結果）。読めなければ空でよい。

    .PARAMETER ProcessId
        たどり始めるプロセスの ID。

    .OUTPUTS
        int の配列（先頭は ProcessId）
    #>
    param(
        [AllowEmptyCollection()][object[]]$Processes = @(),
        [Parameter(Mandatory)][int]$ProcessId
    )

    $ids = [System.Collections.Generic.List[int]]::new()
    $current = $ProcessId
    while ($current -gt 0 -and $current -notin $ids) {
        $ids.Add($current)
        $rows = @($Processes | Where-Object { $_.ProcessId -eq $current })
        if ($rows.Count -eq 0) {
            break
        }
        $current = [int]$rows[0].ParentProcessId
    }
    return $ids.ToArray()
}

function Close-ServiceWindow {
    <#
    .SYNOPSIS
        残っているサービスの窓を閉じる。

    .DESCRIPTION
        C2 や V2 を止めても、それを起動した窓の pwsh はプロンプトに戻って残ることがある。
        stop を流している窓は閉じない。
        WHY: サービスの窓のプロンプトから流すと、窓の pwsh は自分か親になる。閉じると Redis を止める手順と結果の
        一覧へ進まないまま窓ごと消え、Redis が無言で残る。

    .PARAMETER Processes
        プロセスの一覧（Find-ServiceWindowProcess へ渡す形。Get-Process の結果）。

    .PARAMETER TitlePattern
        窓のタイトルの正規表現（Get-SuiteConfig の WindowTitlePattern）。

    .PARAMETER StopProcess
        PID を受け取り、そのプロセスを止める処理。失敗は例外で知らせる。

    .PARAMETER ExcludeIds
        閉じない窓のプロセスの ID（stop を流している自分と親）。
    #>
    param(
        [AllowEmptyCollection()][object[]]$Processes = @(),
        [Parameter(Mandatory)][string]$TitlePattern,
        [Parameter(Mandatory)][scriptblock]$StopProcess,
        [int[]]$ExcludeIds = @()
    )

    foreach ($window in @(Find-ServiceWindowProcess -Processes $Processes -TitlePattern $TitlePattern)) {
        if ($window.Id -in $ExcludeIds) {
            Write-Host "  PowerShell ウィンドウ '$($window.MainWindowTitle)': 流している窓は閉じません" -ForegroundColor Yellow
            continue
        }
        try {
            & $StopProcess $window.Id
            Write-Host "  PowerShell ウィンドウ '$($window.MainWindowTitle)' を閉じる (PID=$($window.Id))" -ForegroundColor Green
        } catch {
            # 既に閉じている場合は無視
            $null = $_
        }
    }
}

function Test-SuiteServiceProcess {
    <#
    .SYNOPSIS
        プロセスの名前とコマンドラインが、指定の形に一致するかを返す。

    .DESCRIPTION
        コマンドラインを読めないプロセス（管理者の窓のものなど、値が空になる）は一致しないと扱う。
        WHY: Suite のサービスだと確かめられないものを止めない。

    .PARAMETER Name
        プロセスの名前（Win32_Process の Name。python.exe など）。

    .PARAMETER CommandLine
        プロセスのコマンドライン（Win32_Process の CommandLine）。

    .PARAMETER Pattern
        コマンドラインの正規表現（Get-SuiteConfig の ServiceProcessPattern）。

    .PARAMETER Names
        プロセスの名前の一覧（Get-SuiteConfig の ServiceProcessNames）。

    .OUTPUTS
        bool
    #>
    param(
        [AllowNull()][AllowEmptyString()][string]$Name = "",
        [AllowNull()][AllowEmptyString()][string]$CommandLine = "",
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$Names
    )

    if (-not $CommandLine.Trim()) {
        return $false
    }
    return ($Name -in $Names -and $CommandLine -match $Pattern)
}

function Find-SuiteServiceProcess {
    <#
    .SYNOPSIS
        プロセスの一覧から、指定の形に一致するものを選ぶ。

    .PARAMETER Processes
        プロセスの一覧（ProcessId, Name, CommandLine を持つもの。Win32_Process の結果）。

    .PARAMETER Pattern
        コマンドラインの正規表現。

    .PARAMETER Names
        プロセスの名前の一覧。

    .PARAMETER ExcludeIds
        選ばないプロセスの ID。

    .OUTPUTS
        一致したプロセスの配列
    #>
    param(
        [AllowEmptyCollection()][object[]]$Processes = @(),
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$Names,
        [int[]]$ExcludeIds = @()
    )

    return @($Processes | Where-Object {
        $_.ProcessId -notin $ExcludeIds -and (Test-SuiteServiceProcess -Name $_.Name -CommandLine $_.CommandLine -Pattern $Pattern -Names $Names)
    })
}

function Stop-LeftoverServiceProcess {
    <#
    .SYNOPSIS
        ポートごとの処理の後に残っている Suite のサービスを、コマンドラインで探して止める。

    .DESCRIPTION
        WHY: ポートの処理は今の設定の接続先しか見ない。ポートやアドレスを書き換える前に起動したサービス、シェルの
        環境変数だけで変えて起動したサービス、.env.dev を退避した後の dev のサービスは、動いたままなのに「停止済み」と
        出る。続けて start すると 2 つ目が開き、同じ consumer group のイベントが 2 つへ分かれて字幕が抜ける。

        見つかってもすぐには止めない。親（uv.exe から python.exe までの連鎖）は子の後を追って終わるので、SettleSec
        待っても消えないものだけを、設定の外で動いていたものとして止める。
        止まったかは一覧で確かめる。既に終わっていると Stop-Process は失敗するが、止める必要がないので失敗にしない。

    .PARAMETER Pattern
        コマンドラインの正規表現（Get-SuiteConfig の ServiceProcessPattern）。

    .PARAMETER Names
        プロセスの名前の一覧（Get-SuiteConfig の ServiceProcessNames）。

    .PARAMETER Failures
        失敗を積む一覧。

    .PARAMETER ListProcesses
        プロセスの一覧（Find-SuiteServiceProcess へ渡す形）を返す処理。読めなければ例外で知らせる。

    .PARAMETER StopProcess
        PID を受け取り、そのプロセスを止める処理。失敗は例外で知らせる。

    .PARAMETER ExcludeIds
        止めないプロセスの ID（stop を流している自分と親）。

    .PARAMETER SettleSec
        親が後を追って終わるのを待つ上限。

    .PARAMETER StopTimeoutSec
        止めた後、一覧から消えるのを待つ上限。

    .PARAMETER PollMs
        一覧を読み直す間隔。

    .OUTPUTS
        none / stopped / failed のいずれか
    #>
    param(
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$Names,
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$Failures,
        [Parameter(Mandatory)][scriptblock]$ListProcesses,
        [Parameter(Mandatory)][scriptblock]$StopProcess,
        [int[]]$ExcludeIds = @(),
        [int]$SettleSec = 3,
        [int]$StopTimeoutSec = 5,
        [int]$PollMs = 200
    )

    $failureName = "設定の外のサービス"
    $listingProblem = "プロセスの一覧を読めないので、設定の外で動いているサービスを確かめられません"
    $readLeftovers = { @(Find-SuiteServiceProcess -Processes @(& $ListProcesses) -Pattern $Pattern -Names $Names -ExcludeIds $ExcludeIds) }

    try {
        $leftovers = @(& $readLeftovers)
        $settleDeadline = (Get-Date).AddSeconds($SettleSec)
        while ($leftovers.Count -gt 0 -and (Get-Date) -lt $settleDeadline) {
            Start-Sleep -Milliseconds $PollMs
            $leftovers = @(& $readLeftovers)
        }
    } catch {
        Add-Failure -List $Failures -Name $failureName -Reason "${listingProblem}: $($_.Exception.Message)"
        return "failed"
    }
    if ($leftovers.Count -eq 0) {
        Write-Host "  なし" -ForegroundColor Gray
        return "none"
    }

    # 親だけを止めても子は残るので、一致したものを全部止める。
    $stopErrors = @{}
    foreach ($leftover in $leftovers) {
        try {
            & $StopProcess ([int]$leftover.ProcessId)
        } catch {
            $stopErrors[[int]$leftover.ProcessId] = $_.Exception.Message
        }
    }

    $leftoverIds = @($leftovers | ForEach-Object { [int]$_.ProcessId })
    $stopDeadline = (Get-Date).AddSeconds($StopTimeoutSec)
    try {
        do {
            $remainingIds = @(& $readLeftovers | ForEach-Object { [int]$_.ProcessId } | Where-Object { $_ -in $leftoverIds })
            if ($remainingIds.Count -eq 0) {
                break
            }
            Start-Sleep -Milliseconds $PollMs
        } while ((Get-Date) -lt $stopDeadline)
    } catch {
        Add-Failure -List $Failures -Name $failureName -Reason "${listingProblem}: $($_.Exception.Message)"
        return "failed"
    }

    foreach ($leftover in $leftovers) {
        $id = [int]$leftover.ProcessId
        if ($id -in $remainingIds) {
            $reason = if ($stopErrors.ContainsKey($id)) { ": $($stopErrors[$id])" } else { "" }
            Add-Failure -List $Failures -Name $failureName -Reason "$($leftover.Name) PID=$id を止められません$reason" -Detail @("タスク マネージャーなどで止めてから流し直してください")
        } elseif (-not $stopErrors.ContainsKey($id)) {
            Write-Host "  設定の外で動いていた $($leftover.Name) PID=${id}: 停止" -ForegroundColor Green
        }
    }
    return $(if ($remainingIds.Count -gt 0) { "failed" } else { "stopped" })
}

function Write-L2RunLoopNotice {
    <#
    .SYNOPSIS
        L2 の run_loop が動いていれば、止めずに黄色で知らせる。

    .DESCRIPTION
        WHY: L2 は対話的に別の窓で動かすものなので、stop は止めない。ただ、「停止完了」だけを読んで dev の L2 を
        残したまま prod を起動すると、2 つの run_loop が同時に動く。L2 には多重起動の防止がない。

    .PARAMETER Processes
        プロセスの一覧（Find-SuiteServiceProcess へ渡す形）。

    .PARAMETER Pattern
        コマンドラインの正規表現（Get-SuiteConfig の L2ProcessPattern）。

    .PARAMETER Names
        プロセスの名前の一覧（Get-SuiteConfig の L2ProcessNames）。
    #>
    param(
        [AllowEmptyCollection()][object[]]$Processes = @(),
        [Parameter(Mandatory)][string]$Pattern,
        [Parameter(Mandatory)][string[]]$Names
    )

    $running = @(Find-SuiteServiceProcess -Processes $Processes -Pattern $Pattern -Names $Names)
    if ($running.Count -gt 0) {
        $labels = @($running | ForEach-Object { "$($_.Name) PID=$($_.ProcessId)" }) -join ", "
        Write-Host "  L2 の run_loop が動いています。aibyss stop では止まりません。L2 の窓で Ctrl+C してください ($labels)" -ForegroundColor Yellow
    }
}

function Get-MissingStopOverride {
    <#
    .SYNOPSIS
        差し替えの JSON で stop-services を流すのに足りない項目を返す。

    .DESCRIPTION
        WHY: 差し替えは、動いている実サービスを巻き込まずにテストするための口。stop はプロセスを本当に
        止めるので、ポートや窓やプロセスのパターンが 1 つでも既定のままだと、テストが実のサービスや窓を
        止めてしまう。

    .PARAMETER Config
        Get-SuiteConfig の結果。

    .OUTPUTS
        足りない項目の名前の配列（揃っていれば空）
    #>
    param([Parameter(Mandatory)]$Config)

    $required = @("repo_root", "window_title_pattern", "service_process_pattern") + @($Config.Ports.Keys | Sort-Object | ForEach-Object { "ports.$_" })
    return @($required | Where-Object { $_ -notin $Config.OverriddenKeys })
}
