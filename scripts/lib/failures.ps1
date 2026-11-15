# ──────────────────────────────────────────────────────────────
# 失敗を集計して赤い一覧で見せる部品
# ──────────────────────────────────────────────────────────────
# WHY: 最初の失敗で止めると、直して流し直すたびに次の失敗に出会う。起動の失敗は積んでおき、
#      最後にまとめて見せる。一覧が 1 件でもあれば呼び出し側は exit 1 で終わる。

function New-FailureList {
    <#
    .SYNOPSIS
        失敗を積むための空の一覧を作る。

    .OUTPUTS
        System.Collections.Generic.List[pscustomobject]
    #>
    # WHY: 先頭のカンマがないと、空の一覧は呼び出し元へ渡るときに $null へ化ける。
    return , [System.Collections.Generic.List[pscustomobject]]::new()
}

function Add-Failure {
    <#
    .SYNOPSIS
        失敗を 1 件積む。

    .PARAMETER List
        New-FailureList の一覧。

    .PARAMETER Name
        失敗したもの（Redis, C2 など）。

    .PARAMETER Reason
        何が起きたか。

    .PARAMETER Detail
        添える行（除外レンジの該当行、次にすることなど）。
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$List,
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Reason,
        [string[]]$Detail = @()
    )
    $List.Add([pscustomobject]@{ Name = $Name; Reason = $Reason; Detail = @($Detail) })
}

function Write-FailureReport {
    <#
    .SYNOPSIS
        失敗の一覧を赤で表示する。

    .PARAMETER List
        New-FailureList の一覧。

    .PARAMETER Title
        一覧の見出し。
    #>
    param(
        [Parameter(Mandatory)][AllowEmptyCollection()][System.Collections.Generic.List[pscustomobject]]$List,
        [string]$Title = "失敗があります"
    )
    $line = "═" * 60
    Write-Host ""
    Write-Host $line -ForegroundColor Red
    Write-Host " $Title ($($List.Count) 件)" -ForegroundColor Red
    Write-Host $line -ForegroundColor Red
    foreach ($failure in $List) {
        Write-Host "[FAIL] $($failure.Name): $($failure.Reason)" -ForegroundColor Red
        foreach ($detail in $failure.Detail) {
            Write-Host "       $detail" -ForegroundColor Red
        }
    }
    Write-Host ""
}
