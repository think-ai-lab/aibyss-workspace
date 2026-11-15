# ──────────────────────────────────────────────────────────────
# Windows の除外ポートレンジを読む部品
# ──────────────────────────────────────────────────────────────
# WHY: Hyper-V などが予約したレンジのポートは、空いて見えても bind できない。サービスの窓では
#      「アクセス権がありません」とだけ出て原因にたどり着きにくいので、起動の失敗に該当行を添える。

function Find-ExcludedPortRangeLine {
    <#
    .SYNOPSIS
        netsh の出力から、指定のポートを含むレンジの行を探す。

    .DESCRIPTION
        見出しは言語で変わるので読まず、数字 2 つで始まる行だけを見る。

    .PARAMETER Text
        netsh int ipv4 show excludedportrange protocol=tcp の出力。

    .PARAMETER Port
        探すポート。

    .OUTPUTS
        該当行（前後の空白を除く）。なければ $null
    #>
    param(
        [AllowEmptyString()][string]$Text = "",
        [Parameter(Mandatory)][int]$Port
    )

    foreach ($line in ($Text -split "\r?\n")) {
        if ($line -match '^\s*(\d+)\s+(\d+)(\s+\*)?\s*$') {
            if ([int]$Matches[1] -le $Port -and $Port -le [int]$Matches[2]) {
                return $line.Trim()
            }
        }
    }
    return $null
}

function Get-ExcludedPortRangeLine {
    <#
    .SYNOPSIS
        netsh を実行して、指定のポートを含む除外レンジの行を返す。

    .PARAMETER Port
        探すポート。

    .OUTPUTS
        該当行。該当しないか netsh を読めなければ $null
    #>
    param([Parameter(Mandatory)][int]$Port)

    $result = Invoke-NativeCapture -FilePath "netsh" -ArgumentList @("int", "ipv4", "show", "excludedportrange", "protocol=tcp") -TimeoutSec 10
    if (-not $result.Started -or $result.ExitCode -ne 0) {
        return $null
    }
    return Find-ExcludedPortRangeLine -Text $result.StdOut -Port $Port
}

function Get-ExcludedPortNote {
    <#
    .SYNOPSIS
        起動の失敗に添える、除外レンジの説明を返す。

    .PARAMETER Port
        起動できなかったサービスのポート。

    .OUTPUTS
        string の配列（該当しなければ空）
    #>
    param([Parameter(Mandatory)][int]$Port)

    $line = Get-ExcludedPortRangeLine -Port $Port
    if ($line) {
        return @("port $Port は Windows の除外レンジに入っています (excludedportrange: $line)")
    }
    return @()
}
