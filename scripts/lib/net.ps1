# ──────────────────────────────────────────────────────────────
# TCP 接続で生死と露出を確かめる部品
# ──────────────────────────────────────────────────────────────
# WHY: Get-NetTCPConnection や netstat は、起動元のシェルによって listener を取りこぼすことがある。
#      「動いているのに停止と出る」「止まっているのにスキップする」を避けるため、
#      一覧を読まず、実際に接続できるかだけで判定する。

function Test-TcpPort {
    <#
    .SYNOPSIS
        指定のアドレスとポートへ TCP 接続できるかを返す。

    .PARAMETER Address
        接続先の IPv4 アドレス。

    .PARAMETER Port
        接続先のポート。

    .PARAMETER TimeoutMs
        待つ上限。Windows は閉じたポートの拒否まで約 2 秒かかるので、これを超えたら繋がらないと扱う。

    .OUTPUTS
        bool
    #>
    param(
        [string]$Address = "127.0.0.1",
        [Parameter(Mandatory)][int]$Port,
        [int]$TimeoutMs = 1000
    )

    $client = [System.Net.Sockets.TcpClient]::new([System.Net.Sockets.AddressFamily]::InterNetwork)
    try {
        $task = $client.ConnectAsync($Address, $Port)
        return ($task.Wait($TimeoutMs) -and $client.Connected)
    } catch {
        # 接続の拒否は Wait が例外で知らせる。
        return $false
    } finally {
        $client.Dispose()
    }
}

function Get-LocalLanAddress {
    <#
    .SYNOPSIS
        この機械の loopback 以外の IPv4 アドレスを返す。

    .DESCRIPTION
        WSL や Hyper-V の仮想 NIC も含める。全 NIC で待ち受けているサービスはそこからも繋がるので、
        露出の検知に使うには多い分には困らない。自動構成の 169.254.x.x は外す。

    .OUTPUTS
        string の配列（見つからなければ空）
    #>
    $addresses = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($nic in [System.Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($nic.OperationalStatus -ne "Up" -or $nic.NetworkInterfaceType -eq "Loopback") {
            continue
        }
        foreach ($unicast in $nic.GetIPProperties().UnicastAddresses) {
            $text = $unicast.Address.ToString()
            if ($unicast.Address.AddressFamily -eq "InterNetwork" -and -not $text.StartsWith("169.254.")) {
                [void]$addresses.Add($text)
            }
        }
    }
    return @($addresses)
}

function Get-ReachableLanTarget {
    <#
    .SYNOPSIS
        指定のアドレスとポートの組のうち、TCP 接続できたものを返す。

    .DESCRIPTION
        WHY: 閉じたポートは毎回上限まで待つことになるので、NIC ごとポートごとに順番に試すと
        十数秒かかる。全部を同時に試して、合計の待ち時間を上限 1 回分に抑える。

    .PARAMETER Ports
        確かめるポート。

    .PARAMETER Addresses
        確かめるアドレス。

    .PARAMETER TimeoutMs
        全体で待つ上限。

    .OUTPUTS
        PSCustomObject（Address, Port）の配列
    #>
    param(
        [int[]]$Ports = @(),
        [string[]]$Addresses = @(),
        [int]$TimeoutMs = 500
    )

    $attempts = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($address in $Addresses) {
        foreach ($port in $Ports) {
            $client = [System.Net.Sockets.TcpClient]::new([System.Net.Sockets.AddressFamily]::InterNetwork)
            $attempts.Add([pscustomobject]@{
                Address = $address
                Port    = $port
                Client  = $client
                Task    = $client.ConnectAsync($address, $port)
            })
        }
    }
    if ($attempts.Count -eq 0) {
        return @()
    }

    try {
        $tasks = [System.Threading.Tasks.Task[]]@($attempts | ForEach-Object { $_.Task })
        [void][System.Threading.Tasks.Task]::WaitAll($tasks, $TimeoutMs)
    } catch {
        # 拒否された接続があると例外になる。繋がったかどうかは下で 1 件ずつ見る。
        $null = $_
    }

    $reachable = [System.Collections.Generic.List[pscustomobject]]::new()
    foreach ($attempt in $attempts) {
        if ($attempt.Task.Status -eq "RanToCompletion" -and $attempt.Client.Connected) {
            $reachable.Add([pscustomobject]@{ Address = $attempt.Address; Port = $attempt.Port })
        }
        $attempt.Client.Dispose()
    }
    return $reachable.ToArray()
}
