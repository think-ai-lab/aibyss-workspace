# 実行せずに確かめられることのテスト（構文、bat の形、公開してよい内容か）。
param([string]$ResultPath = "")

. (Join-Path $PSScriptRoot "_harness.ps1")
. (Join-Path $script:ScriptsDir "lib/check-results.ps1")

$script:AllPs1 = @(Get-ChildItem -LiteralPath $script:ScriptsDir -Recurse -File -Filter "*.ps1")
$script:Bats = @(Get-ChildItem -LiteralPath $script:ScriptsDir -File -Filter "*.bat")
$script:Cmds = @(Get-ChildItem -LiteralPath $script:TestsDir -Recurse -File -Filter "*.cmd")

function Read-ScriptAst {
    <#
    .SYNOPSIS
        スクリプトを実行せずに構文解析する。

    .PARAMETER Path
        ファイルのパス。

    .OUTPUTS
        PSCustomObject（Ast, Errors）
    #>
    param([string]$Path)
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$tokens, [ref]$errors)
    return [pscustomobject]@{ Ast = $ast; Errors = @($errors) }
}

function Assert-AsciiCrlf {
    <#
    .SYNOPSIS
        ファイルが ASCII だけで、改行がすべて CRLF であることを確かめる。

    .PARAMETER Path
        ファイルのパス。
    #>
    param([string]$Path)
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        Assert-True ($bytes[$i] -lt 0x80) "$Path に ASCII 以外があります (offset $i)"
        if ($bytes[$i] -eq 0x0A) {
            Assert-True ($i -gt 0 -and $bytes[$i - 1] -eq 0x0D) "$Path に CRLF でない改行があります (offset $i)"
        }
    }
}

Invoke-TestCase "scripts-are-found" {
    # 探す場所を誤って 0 件のまま通らないように。
    Assert-True ($script:AllPs1.Count -ge 15) "ps1: $($script:AllPs1.Count)"
    Assert-Equal 3 $script:Bats.Count
    Assert-True ($script:Cmds.Count -ge 5)
}

Invoke-TestCase "every-ps1-parses" {
    foreach ($file in $script:AllPs1) {
        $parsed = Read-ScriptAst -Path $file.FullName
        Assert-Equal 0 $parsed.Errors.Count "$($file.Name): $($parsed.Errors -join ' / ')"
    }
}

Invoke-TestCase "variable-names-have-no-japanese-glued-on" {
    # "$name件" のように書くと、PowerShell は「name件」という別の変数として読む（実行時まで分からない）。
    foreach ($file in $script:AllPs1) {
        $variables = (Read-ScriptAst -Path $file.FullName).Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.VariableExpressionAst] }, $true)
        foreach ($variable in $variables) {
            Assert-True ($variable.VariablePath.UserPath -cmatch '^[\x00-\x7F]*$') "$($file.Name): `$$($variable.VariablePath.UserPath)"
        }
    }
}

Invoke-TestCase "lib-functions-have-a-docstring" {
    foreach ($file in @(Get-ChildItem -LiteralPath (Join-Path $script:ScriptsDir "lib") -File -Filter "*.ps1")) {
        $functions = (Read-ScriptAst -Path $file.FullName).Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
        Assert-True (@($functions).Count -gt 0) "$($file.Name) に関数がありません"
        foreach ($function in $functions) {
            $help = $function.GetHelpContent()
            Assert-True ($help -and $help.Synopsis) "$($file.Name): $($function.Name) に docstring がありません"
        }
    }
}

Invoke-TestCase "lib-directory-is-tracked-by-git" {
    # ルートの .gitignore の lib/ に巻き込まれると、clone したときに lib がなくて全部動かない。
    $git = Invoke-NativeCapture -FilePath "git" -ArgumentList @("-C", $script:ScriptsDir, "check-ignore", "--no-index", "-q", "lib/net.ps1")
    if ($git.Started -and $git.ExitCode -ne 128) {
        Assert-Equal 1 $git.ExitCode "scripts/lib が git の対象外になっています"
    }
}

Invoke-TestCase "start-and-status-do-not-trust-port-listings" {
    # Get-NetTCPConnection や netstat は、起動元のシェルによって listener を取りこぼす。
    $files = @(Get-ChildItem -LiteralPath (Join-Path $script:ScriptsDir "lib") -File -Filter "*.ps1") +
        @(Get-Item -LiteralPath (Join-Path $script:ScriptsDir "start-services.ps1"), (Join-Path $script:ScriptsDir "status.ps1"))
    foreach ($file in $files) {
        $commands = (Read-ScriptAst -Path $file.FullName).Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($command in $commands) {
            Assert-True ($command.GetCommandName() -notin @("Get-NetTCPConnection", "netstat")) "$($file.Name) が $($command.GetCommandName()) を使っています"
        }
    }
}

Invoke-TestCase "stop-reads-the-port-listing-only-to-find-the-owner" {
    # 生死の判定は接続で行う。-State Listen は listener を返さない環境があるので使わない。
    $ast = (Read-ScriptAst -Path (Join-Path $script:ScriptsDir "stop-services.ps1")).Ast
    $listings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @("Get-NetTCPConnection", "netstat") }, $true))
    Assert-True ($listings.Count -ge 1) "持ち主を探す処理が見つかりません"
    foreach ($listing in $listings) {
        $parent = $listing.Parent
        while ($parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
            $parent = $parent.Parent
        }
        Assert-Equal "Find-PortOwner" $parent.Name $listing.Extent.Text
        Assert-NotMatch $listing.Extent.Text '-State\b'
    }
}

Invoke-TestCase "drill-reads-the-port-listing-only-to-find-the-owner" {
    # ドリルも同じ。V2 の生死は /health で見て、一覧は「V2 が起動し直されていないか」を PID で比べるためだけに読む。
    $ast = (Read-ScriptAst -Path (Join-Path $script:ScriptsDir "drill-redis-restart.ps1")).Ast
    $listings = @($ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -in @("Get-NetTCPConnection", "netstat") }, $true))
    Assert-True ($listings.Count -ge 1) "持ち主を探す処理が見つかりません"
    foreach ($listing in $listings) {
        $parent = $listing.Parent
        while ($parent -and $parent -isnot [System.Management.Automation.Language.FunctionDefinitionAst]) {
            $parent = $parent.Parent
        }
        Assert-Equal "Find-PortOwner" $parent.Name $listing.Extent.Text
        Assert-NotMatch $listing.Extent.Text '-State\b'
    }
}

Invoke-TestCase "tests-do-not-hand-real-ports-to-child-scripts" {
    # 実のポートを渡すと、拒否するはずのコードが退行したときに、テストが実サービスへ接続してしまう。
    $files = @(Get-ChildItem -LiteralPath $script:TestsDir -File -Filter "test-*.ps1")
    Assert-True ($files.Count -ge 5) "テストが見つかりません: $($files.Count)"
    foreach ($file in $files) {
        $commands = (Read-ScriptAst -Path $file.FullName).Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] -and $node.GetCommandName() -eq "Invoke-ChildScript" }, $true)
        foreach ($command in $commands) {
            Assert-NotMatch $command.Extent.Text '\b(6379|15021|8100|8101|3200|18080)\b' $file.Name
        }
    }
}

Invoke-TestCase "scripts-run-in-pwsh-only" {
    # Windows PowerShell 5.1 へ落とさない。BOM のない UTF-8 の .ps1 を読めず、構文エラーになる。
    foreach ($file in @(Get-Item -LiteralPath (Join-Path $script:ScriptsDir "start-services.ps1"))) {
        $commands = (Read-ScriptAst -Path $file.FullName).Ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
        foreach ($command in $commands) {
            Assert-True ($command.CommandElements[0].Extent.Text -notmatch 'powershell(\.exe)?') "$($file.Name): $($command.Extent.Text)"
        }
    }
    Assert-NotMatch (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "start-services.ps1") -Raw) 'powershell\.exe' "フォールバックを残さない"
}

Invoke-TestCase "scripts-that-need-empty-environment-values-require-7-5" {
    # 7.4 以前の .NET では空文字の環境変数を作れず、スモークは前提を通ったあとで止まる。check-all と run-all は
    # そのスモークのテストを流すので同じ。入口の #Requires で分かるようにする。
    # L2, C2, V2 の run スクリプトも同じ理由で 7.5 を求めるので、start, stop, status と aibyss も揃える。
    # 揃えないと、start は窓を開いてから窓の中で落ち、上限まで待って「応答なし」としか言えない。
    foreach ($relative in @("aibyss.ps1", "start-services.ps1", "stop-services.ps1", "status.ps1", "smoke-real-e2e.ps1", "smoke-grounded-e2e.ps1", "check-all.ps1", "tests/run-all.ps1")) {
        $required = (Read-ScriptAst -Path (Join-Path $script:ScriptsDir $relative)).Ast.ScriptRequirements.RequiredPSVersion
        Assert-Equal ([version]"7.5") $required $relative
    }
}

Invoke-TestCase "help-comment-is-not-glued-to-requires" {
    # #Requires の次の行がヘルプのコメント（<#）だと、Get-Help がヘルプを見つけられず構文の行しか出さない。
    # 間に空行を置く。スクリプトの使い方を Get-Help で読めなくなるので、ps1 すべてで確かめる。
    foreach ($file in $script:AllPs1) {
        $lines = @(Get-Content -LiteralPath $file.FullName -TotalCount 2)
        if ($lines.Count -ge 2 -and $lines[0] -match '^#Requires\b') {
            Assert-True ($lines[1] -notmatch '^\s*<#') "$($file.Name): #Requires の直後の行がヘルプのコメントです。空行を置いてください"
        }
    }
}

Invoke-TestCase "bats-are-ascii-crlf-and-relative" {
    foreach ($bat in $script:Bats) {
        Assert-AsciiCrlf -Path $bat.FullName
        $text = Get-Content -LiteralPath $bat.FullName -Raw
        Assert-Match $text 'start "aibyss" cmd /k pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0aibyss\.ps1" ' $bat.Name
        Assert-NotMatch $text '(?i)\bpause\b' "$($bat.Name): 窓は cmd /k で残すので pause は使わない"
        Assert-NotMatch $text '[A-Za-z]:\\' "$($bat.Name): 手元のパスを書かない"
    }
}

Invoke-TestCase "bats-call-the-right-commands" {
    Assert-Match (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "aibyss-start-dev.bat") -Raw) 'aibyss\.ps1" start dev -Irodori'
    Assert-Match (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "aibyss-start-prod.bat") -Raw) 'aibyss\.ps1" start prod -Irodori'
    Assert-Match (Get-Content -LiteralPath (Join-Path $script:ScriptsDir "aibyss-stop.bat") -Raw) 'aibyss\.ps1" stop -StopRedis'
}

Invoke-TestCase "test-cmds-are-ascii-crlf" {
    Assert-True ("pwsh-utf8.cmd" -in @($script:Cmds | ForEach-Object { $_.Name }))
    foreach ($cmd in $script:Cmds) {
        Assert-AsciiCrlf -Path $cmd.FullName
    }
}

Invoke-TestCase "known-failures-file-is-valid-and-the-fixed-v2-type-errors-are-gone" {
    $known = Read-KnownFailureId -Path (Join-Path $script:ScriptsDir "known-failures.json")
    # V2 の型エラー 3 件は直した。一覧に残っていると、check-all は「解消済みが残っている」で失敗する。
    foreach ($id in @(
        "v2::typecheck::src/events.ts::TS2352#1",
        "v2::typecheck::src/events.ts::TS2352#2",
        "v2::typecheck::src/schema.ts::TS2769#1"
    )) {
        Assert-True ($id -notin @($known["v2"])) $id
    }
    Assert-Equal 0 @($known["l2"]).Count
}

Invoke-TestCase "redis-test-is-kept-apart-from-the-real-redis" {
    # 統合テストは CLIENT KILL や XGROUP DESTROY を流す。本番の redis と取り違えないよう、別のポート、loopback、
    # tmpfs、profile 付きにしてある。check-all の宛先もそのポートを指す。
    $compose = Get-Content -LiteralPath (Join-Path (Split-Path -Parent $script:ScriptsDir) "docker-compose.yml") -Raw -Encoding UTF8
    $testBlock = [regex]::Match($compose, '(?ms)^  redis-test:\r?\n(.*?)(?=^  \S|^\S|\z)').Groups[1].Value
    Assert-True $testBlock "redis-test が見つかりません"
    Assert-Match $testBlock 'profiles:\s*\["test"\]'
    Assert-Match $testBlock '"127\.0\.0\.1:16379:6379"'
    Assert-Match $testBlock '(?m)^\s+tmpfs:\s*\r?\n\s+-\s+/data\s*$'
    Assert-Match $testBlock '--appendonly no'
    Assert-NotMatch $testBlock '(?m)^\s+volumes:'
    Assert-NotMatch $testBlock '(?m)^\s+restart:'

    # 本番の redis は profile なしで、今までどおり loopback の 6379 と volume。
    $realBlock = [regex]::Match($compose, '(?ms)^  redis:\r?\n(.*?)(?=^  \S|^\S|\z)').Groups[1].Value
    Assert-True $realBlock "redis が見つかりません"
    Assert-Match $realBlock '"127\.0\.0\.1:6379:6379"'
    Assert-Match $realBlock 'redis_data:/data'
    Assert-NotMatch $realBlock 'profiles:'

    $checkAll = Get-Content -LiteralPath (Join-Path $script:ScriptsDir "check-all.ps1") -Raw -Encoding UTF8
    Assert-Match $checkAll '"redis://127\.0\.0\.1:16379/0"'
    # compose の呼び出しは、名前を挙げた redis-test だけに向ける。止める操作を混ぜると本番の redis まで止まる。
    $composeCalls = @([regex]::Matches($checkAll, '(?s)@\(\s*"compose".*?\)') | ForEach-Object { $_.Value })
    Assert-True ($composeCalls.Count -ge 2) "compose の呼び出しが見つかりません"
    foreach ($call in $composeCalls) {
        Assert-Match $call '"redis-test"\s*$|"redis-test"\s*\)' $call
        Assert-NotMatch $call '"(down|stop)"' $call
    }
}

Invoke-TestCase "documents-do-not-open-services-to-the-lan" {
    # C2 の API は認証がない。手順書のとおりに --host 0.0.0.0 で起動すると、発話の読み取りと正史への書き込みが
    # LAN へ出る。aibyss start はこの状態を赤くするので、文書と点検も食い違う。
    # VOICEVOX も認証がないので、-p には 127.0.0.1 を付ける。版は固定する（latest だと、pull のたびに中身が変わる）。
    $wsDir = Split-Path -Parent $script:ScriptsDir
    $git = Invoke-NativeCapture -FilePath "git" -ArgumentList @("-C", $wsDir, "ls-files", "-z", "--", "*.md")
    if ($git.Started -and $git.ExitCode -eq 0) {
        $documents = @($git.StdOut -split "`0" | Where-Object { $_ } | ForEach-Object { Join-Path $wsDir $_ })
        # 探す場所を誤って 0 件のまま通らないように。
        Assert-True ($documents.Count -ge 10) "文書が見つかりません: $($documents.Count)"
    } else {
        # git のない写しでは、ディレクトリにある .md を見る（scripts だけの写しなら 0 件）。
        $documents = @(Get-ChildItem -LiteralPath $wsDir -Recurse -File -Filter "*.md" | ForEach-Object { $_.FullName })
    }
    foreach ($document in $documents) {
        $text = Get-Content -LiteralPath $document -Raw -Encoding UTF8
        $name = Split-Path -Leaf $document
        Assert-NotMatch "$text" '--host\s+0\.0\.0\.0' $name
        Assert-NotMatch "$text" '-p\s+(0\.0\.0\.0:)?\d+:50021' "${name}: VOICEVOX を LAN へ開いています"
        Assert-NotMatch "$text" 'voicevox_engine:latest' "${name}: VOICEVOX の版が決まっていません"
    }
}

Invoke-TestCase "scripts-hold-nothing-private" {
    # 公開するリポジトリなので、手元のドライブのパスや実際の LAN のアドレスを書かない。例示は 192.0.2.x を使う。
    $drivePath = '(?<![A-Za-z])T:[\\/]'
    $privateNet = '\b19' + '2\.168\.\d'
    $files = @(Get-ChildItem -LiteralPath $script:ScriptsDir -Recurse -File | Where-Object { $_.Extension -in @(".ps1", ".bat", ".cmd", ".json", ".py") })
    Assert-True ($files.Count -ge 20)
    foreach ($file in $files) {
        $text = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8
        Assert-NotMatch "$text" $drivePath "$($file.Name): 手元のパス"
        Assert-NotMatch "$text" $privateNet "$($file.Name): 実際の LAN のアドレス"
    }
}

Complete-TestFile -ResultPath $ResultPath
