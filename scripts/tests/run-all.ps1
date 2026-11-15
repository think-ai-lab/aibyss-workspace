#Requires -Version 7.5

<#
.SYNOPSIS
    scripts/tests の pwsh テストをすべて流す。

.DESCRIPTION
    test-*.ps1 を 1 ファイルずつ別のプロセスで流し、結果をまとめる。実サービスには触らない。
    途中で落ちて結果を残せなかったファイルも失敗として数える。

.PARAMETER ResultPath
    まとめた結果の json の書き出し先。total（件数）と failed（失敗の ID）を持つ。

.PARAMETER Filter
    流すファイル名を絞るワイルドカード（例: test-smoke*）。

.EXAMPLE
    pwsh -File scripts/tests/run-all.ps1

.NOTES
    終了コード: 0 = 全部成功 / 1 = 失敗あり
#>

param(
    [string]$ResultPath = "",
    [string]$Filter = "test-*"
)

$ErrorActionPreference = "Stop"
Set-StrictMode -Version Latest

$total = 0
$failed = [System.Collections.Generic.List[string]]::new()
$workDir = Join-Path ([System.IO.Path]::GetTempPath()) "aibyss-test-results-$([guid]::NewGuid().ToString('N').Substring(0, 12))"
if ($env:AIBYSS_TEST_TMP) {
    $workDir = Join-Path $env:AIBYSS_TEST_TMP (Split-Path -Leaf $workDir)
}
New-Item -ItemType Directory -Force -Path $workDir | Out-Null

$pwsh = (Get-Process -Id $PID).Path
try {
    foreach ($file in (Get-ChildItem -LiteralPath $PSScriptRoot -File | Where-Object { $_.Name -like "$Filter.ps1" } | Sort-Object Name)) {
        $stem = $file.BaseName
        $fileResult = Join-Path $workDir "$stem.json"
        Write-Host "── $($file.Name)" -ForegroundColor Cyan
        & $pwsh -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $file.FullName -ResultPath $fileResult | Out-Host
        $exitCode = $LASTEXITCODE

        if (-not (Test-Path -LiteralPath $fileResult)) {
            # 結果を残せないまま落ちた。緑にしない。
            $total += 1
            $failed.Add("${stem}::crashed-exit-$exitCode")
            Write-Host "  [FAIL] 結果を残さずに終了しました (exit $exitCode)" -ForegroundColor Red
            continue
        }

        $result = Get-Content -LiteralPath $fileResult -Raw -Encoding UTF8 | ConvertFrom-Json
        $total += [int]$result.total
        foreach ($name in @($result.failed)) {
            $failed.Add("${stem}::$name")
        }
        if ($exitCode -ne 0 -and @($result.failed).Count -eq 0) {
            $failed.Add("${stem}::exit-$exitCode")
        }
    }
} finally {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
}

# WHY: 探す場所や -Filter を誤って 1 件も流れないとき、緑で終わらせない。
if ($total -eq 0) {
    $failed.Add("no-tests")
}

Write-Host ""
if ($failed.Count -gt 0) {
    Write-Host "失敗 $($failed.Count) 件 / 全 $total 件" -ForegroundColor Red
    $failed | ForEach-Object { Write-Host "  $_" -ForegroundColor Red }
} else {
    Write-Host "全 $total 件 成功" -ForegroundColor Green
}

if ($ResultPath) {
    [ordered]@{ total = $total; failed = @($failed) } | ConvertTo-Json | Set-Content -LiteralPath $ResultPath -Encoding UTF8
}
exit $(if ($failed.Count -gt 0) { 1 } else { 0 })
