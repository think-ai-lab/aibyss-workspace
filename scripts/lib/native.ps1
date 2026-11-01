# ──────────────────────────────────────────────────────────────
# 外部コマンドの終了コードと出力を受け取る部品
# ──────────────────────────────────────────────────────────────

function Invoke-NativeCapture {
    <#
    .SYNOPSIS
        外部コマンドを起動し、終了コードと出力をまとめて返す。

    .DESCRIPTION
        WHY: 判定に使うコマンドが固まると、起動スクリプトごと止まって何も表示されなくなる。
        時間の上限を持たせて、固まったことも失敗として扱えるようにする。
        環境の変更はこの子プロセスにだけ渡し、呼び出し元のシェルは変えない。

    .PARAMETER FilePath
        コマンド名または実行ファイルのパス。PATH から探すので .cmd も起動できる。

    .PARAMETER ArgumentList
        引数。1 要素が 1 引数になる。

    .PARAMETER TimeoutSec
        上限秒数。超えたらプロセスツリーごと止めて TimedOut を立てる。

    .PARAMETER WorkingDirectory
        作業ディレクトリ。空なら呼び出し元と同じ。

    .PARAMETER Environment
        子プロセスへ渡す環境の変更。値が $null の名前は外し、空文字は空のまま渡す。

    .PARAMETER OutputEncoding
        出力を読むときの文字コード。既定は UTF-8。

    .OUTPUTS
        PSCustomObject。Started（起動できたか）, TimedOut, ExitCode（終わらなければ $null）, StdOut, StdErr
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int]$TimeoutSec = 30,
        [string]$WorkingDirectory = "",
        [hashtable]$Environment = @{},
        [System.Text.Encoding]$OutputEncoding = $null
    )

    $notStarted = [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = $null; StdOut = ""; StdErr = "" }

    $command = Get-Command $FilePath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) {
        return $notStarted
    }

    $encoding = if ($OutputEncoding) { $OutputEncoding } else { [System.Text.UTF8Encoding]::new($false) }
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($command.Source)
    foreach ($argument in $ArgumentList) {
        $startInfo.ArgumentList.Add($argument)
    }
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    $startInfo.StandardOutputEncoding = $encoding
    $startInfo.StandardErrorEncoding = $encoding
    if ($WorkingDirectory) {
        $startInfo.WorkingDirectory = $WorkingDirectory
    }
    foreach ($name in $Environment.Keys) {
        if ($null -eq $Environment[$name]) {
            [void]$startInfo.Environment.Remove($name)
        } else {
            $startInfo.Environment[$name] = [string]$Environment[$name]
        }
    }

    try {
        $process = [System.Diagnostics.Process]::Start($startInfo)
    } catch {
        return $notStarted
    }

    try {
        # WHY: 片方の出力を読み切るまで待つと、もう片方のパイプが詰まって固まる。両方を同時に読む。
        $stdoutTask = $process.StandardOutput.ReadToEndAsync()
        $stderrTask = $process.StandardError.ReadToEndAsync()

        $finished = $process.WaitForExit($TimeoutSec * 1000)
        if (-not $finished) {
            try { $process.Kill($true) } catch { $null = $_ }
        }

        # WHY: 孫プロセスがパイプを持ったまま残ると読み取りが終わらないので、ここにも上限を置く。
        $stdout = if ($stdoutTask.Wait(5000)) { $stdoutTask.Result } else { "" }
        $stderr = if ($stderrTask.Wait(5000)) { $stderrTask.Result } else { "" }

        return [pscustomobject]@{
            Started  = $true
            TimedOut = -not $finished
            ExitCode = if ($finished) { $process.ExitCode } else { $null }
            StdOut   = $stdout
            StdErr   = $stderr
        }
    } finally {
        $process.Dispose()
    }
}
