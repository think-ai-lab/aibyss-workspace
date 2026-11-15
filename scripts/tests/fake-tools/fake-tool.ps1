# ──────────────────────────────────────────────────────────────
# テスト用の偽のコマンド（docker.cmd などから呼ばれる）
# ──────────────────────────────────────────────────────────────
# PATH の先頭に fake-tools を置くと、docker や uv の呼び出しがここへ来る。実物には触らない。
# 振る舞いは FAKE_TOOL_SCENARIO の JSON で決める。呼び出しは JSON Lines で記録する。
#
# 引数は .cmd が FAKE_TOOL_ARGS へ入れた生の文字列から読む。
# WHY: pwsh -File の引数で受けると、--junitxml=C:\x のような値がコロンの位置で 2 つに割れる。
#
# シナリオの形:
#   { "log": "<記録の先>", "capture_env": ["名前", ...],
#     "tools": { "docker": [ { "match": "^info", "stdout": "...", "stderr": "...", "exit": 0,
#                              "copy_from": "<元ファイル>", "copy_to_arg": "--junitxml=(.+)",
#                              "write_files": [ { "dir_env": "環境変数", "name": "ファイル名", "content": "..." } ] } ] } }

$tool = $args[0]
$toolArguments = @(
    [regex]::Matches([string]$env:FAKE_TOOL_ARGS, '"([^"]*)"|(\S+)') | ForEach-Object {
        if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value }
    }
)
$joined = $toolArguments -join " "

$scenario = Get-Content -LiteralPath $env:FAKE_TOOL_SCENARIO -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable

$captured = @{}
foreach ($name in @($scenario["capture_env"])) {
    if ($name) {
        # 空文字と未設定を区別して残す（L2_OBS_WS_URL のテストに要る）。
        $captured[$name] = [Environment]::GetEnvironmentVariable($name)
    }
}
$record = @{ tool = $tool; args = @($toolArguments); joined = $joined; cwd = (Get-Location).Path; env = $captured } | ConvertTo-Json -Compress -Depth 4
Add-Content -LiteralPath $scenario["log"] -Value $record -Encoding UTF8

function Write-RawBytes {
    <#
    .SYNOPSIS
        文字列を UTF-8 のまま標準出力か標準エラーへ書く。

    .DESCRIPTION
        WHY: [Console]::OutputEncoding を変えると、同じ窓のない console を共有する親にも影響する。

    .PARAMETER Stream
        書き込み先のストリーム。

    .PARAMETER Text
        書く文字列。
    #>
    param($Stream, [string]$Text)
    $bytes = [System.Text.UTF8Encoding]::new($false).GetBytes($Text)
    $Stream.Write($bytes, 0, $bytes.Length)
    $Stream.Flush()
}

foreach ($rule in @($scenario["tools"][$tool])) {
    if ($null -eq $rule) {
        continue
    }
    if ($joined -notmatch $rule["match"]) {
        continue
    }

    if ($rule.ContainsKey("copy_from") -and $rule.ContainsKey("copy_to_arg")) {
        foreach ($argument in $toolArguments) {
            if ($argument -match $rule["copy_to_arg"]) {
                Copy-Item -LiteralPath $rule["copy_from"] -Destination $Matches[1] -Force
            }
        }
    }
    if ($rule.ContainsKey("write_files")) {
        foreach ($file in @($rule["write_files"])) {
            $directory = [Environment]::GetEnvironmentVariable($file["dir_env"])
            New-Item -ItemType Directory -Force -Path $directory | Out-Null
            Set-Content -LiteralPath (Join-Path $directory $file["name"]) -Value $file["content"] -Encoding UTF8
        }
    }
    if ($rule.ContainsKey("stdout")) {
        Write-RawBytes -Stream ([Console]::OpenStandardOutput()) -Text $rule["stdout"]
    }
    if ($rule.ContainsKey("stderr")) {
        Write-RawBytes -Stream ([Console]::OpenStandardError()) -Text $rule["stderr"]
    }
    $exitCode = if ($rule.ContainsKey("exit")) { [int]$rule["exit"] } else { 0 }
    exit $exitCode
}

Write-RawBytes -Stream ([Console]::OpenStandardError()) -Text "fake-tool: no rule for '$tool $joined'`n"
exit 97
