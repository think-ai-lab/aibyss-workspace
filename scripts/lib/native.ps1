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
        待っている間に Ctrl+C で止められたら、子もプロセスツリーごと止める。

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

    .OUTPUTS
        PSCustomObject。Started（起動できたか）, TimedOut, ExitCode（終わらなければ $null）, StdOut, StdErr
    #>
    param(
        [Parameter(Mandatory)][string]$FilePath,
        [string[]]$ArgumentList = @(),
        [int]$TimeoutSec = 30,
        [string]$WorkingDirectory = "",
        [hashtable]$Environment = @{}
    )

    $notStarted = [pscustomobject]@{ Started = $false; TimedOut = $false; ExitCode = $null; StdOut = ""; StdErr = "" }

    $command = Get-Command $FilePath -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) {
        return $notStarted
    }

    $encoding = [System.Text.UTF8Encoding]::new($false)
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

        # WHY: 上限の時間をまとめて待つと、その間は PowerShell の停止（Ctrl+C）で割り込めない。子は窓のない別の console で
        #      動くので Ctrl+C も届かず、固まったテストを 30 分の上限まで止められなくなる。短く待ち直して、止められる隙を作る。
        $deadline = [datetime]::UtcNow.AddSeconds($TimeoutSec)
        do {
            $finished = $process.WaitForExit(200)
        } while (-not $finished -and [datetime]::UtcNow -lt $deadline)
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
        # WHY: 途中で止められたときも、窓のない子を残さない（残ると、誰にも見えないまま動き続ける）。
        if (-not $process.HasExited) {
            try { $process.Kill($true) } catch { $null = $_ }
        }
        $process.Dispose()
    }
}
