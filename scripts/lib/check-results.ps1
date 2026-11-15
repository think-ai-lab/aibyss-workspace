# ──────────────────────────────────────────────────────────────
# テストの結果ファイルを読み、失敗の集合を比べる部品
# ──────────────────────────────────────────────────────────────
# WHY: 判定は junit と json の結果ファイルで行う。標準出力の文言はツールの更新で変わるので頼らない。
#      失敗は "<リポ>::<ツール>::<テストの識別子>" の ID で扱い、known-failures.json と集合で比べる。

function Get-PytestFailureId {
    <#
    .SYNOPSIS
        pytest の junit XML から、失敗したテストの ID を読む。

    .PARAMETER Path
        junit XML のパス。

    .PARAMETER Repo
        リポの略号（l2 / c2）。

    .OUTPUTS
        PSCustomObject（TestCount, SkippedCount, FailureIds）。TestCount は skip を含む。
        SkippedCount は junit の skipped 要素の数（pytest は xfail もこの要素で書くので、含む）
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Repo
    )

    [xml]$document = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
    $failureIds = [System.Collections.Generic.List[string]]::new()
    $testCases = @($document.SelectNodes("//testcase"))
    $skipped = 0
    foreach ($testCase in $testCases) {
        if ($testCase.SelectSingleNode("skipped")) {
            $skipped += 1
        }
        if ($testCase.SelectSingleNode("failure|error")) {
            # 収集の失敗は classname が空で、name にモジュール名が入る。
            $className = $testCase.GetAttribute("classname")
            $name = $testCase.GetAttribute("name")
            $identifier = if ($className) { "${className}::$name" } else { $name }
            $failureIds.Add("${Repo}::pytest::$identifier")
        }
    }
    return [pscustomobject]@{ TestCount = $testCases.Count; SkippedCount = $skipped; FailureIds = $failureIds.ToArray() }
}

function Get-VitestFailureId {
    <#
    .SYNOPSIS
        vitest の json レポートから、失敗したテストの ID を読む。

    .PARAMETER Path
        json のパス。

    .PARAMETER Repo
        リポの略号（v2）。

    .PARAMETER RootDir
        リポのルート。ID のパスを相対にして、置き場所で ID が変わらないようにする。

    .OUTPUTS
        PSCustomObject（TestCount, SkippedCount, FailureIds）。TestCount は skip を含む
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Repo,
        [Parameter(Mandatory)][string]$RootDir
    )

    $report = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $root = ($RootDir -replace '\\', '/').TrimEnd('/') + '/'
    $failureIds = [System.Collections.Generic.List[string]]::new()
    $testCount = 0
    $skipped = 0
    foreach ($fileResult in @($report.testResults)) {
        $file = $fileResult.name -replace '\\', '/'
        if ($file.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) {
            $file = $file.Substring($root.Length)
        }
        $assertions = @($fileResult.assertionResults)
        $testCount += $assertions.Count
        # describe.skip と it.todo は exit 0 のまま、この 3 つの status で並ぶ。
        $skipped += @($assertions | Where-Object { $_.status -in @("pending", "skipped", "todo") }).Count
        foreach ($assertion in $assertions) {
            if ($assertion.status -eq "failed") {
                $failureIds.Add("${Repo}::vitest::${file}::$($assertion.fullName)")
            }
        }
        # WHY: import に失敗したファイルは assertionResults が空で、ファイルの status だけが failed になる。
        if ($fileResult.status -eq "failed" -and -not @($assertions | Where-Object { $_.status -eq "failed" })) {
            $failureIds.Add("${Repo}::vitest::${file}::(load)")
        }
    }
    return [pscustomobject]@{ TestCount = $testCount; SkippedCount = $skipped; FailureIds = $failureIds.ToArray() }
}

function Get-TscFailureId {
    <#
    .SYNOPSIS
        tsc の出力から、型エラーの ID を読む。

    .DESCRIPTION
        tsc には結果ファイルの形式がないので、--pretty false の固定の書式
        「path(line,col): error TSnnnn: ...」だけを読む。

        ID に行番号を入れない。
        WHY: 関係のない行の追加で ID が変わると、既知の失敗が新しい失敗に見えてしまう。
        同じファイルで同じコードのエラーは #1, #2 と数えるので、増えれば新しい失敗として分かる。

    .PARAMETER Text
        tsc の標準出力。

    .PARAMETER Repo
        リポの略号（v2）。

    .OUTPUTS
        string の配列（ID）
    #>
    param(
        [AllowEmptyString()][string]$Text = "",
        [Parameter(Mandatory)][string]$Repo
    )

    $seen = @{}
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($line in ($Text -split "\r?\n")) {
        $key = $null
        if ($line -match '^(?<file>.+?)\(\d+,\d+\): error (?<code>TS\d+):') {
            $key = "$($Matches['file'] -replace '\\', '/')::$($Matches['code'])"
        } elseif ($line -match '^error (?<code>TS\d+):') {
            $key = "(global)::$($Matches['code'])"
        }
        if ($key) {
            $seen[$key] = 1 + $(if ($seen.ContainsKey($key)) { $seen[$key] } else { 0 })
            $ids.Add("${Repo}::typecheck::$key#$($seen[$key])")
        }
    }
    return $ids.ToArray()
}

function Get-WsTestFailureId {
    <#
    .SYNOPSIS
        scripts/tests/run-all.ps1 の結果 json から、失敗したテストの ID を読む。

    .PARAMETER Path
        結果 json のパス。

    .OUTPUTS
        PSCustomObject（TestCount, FailureIds）
    #>
    param([Parameter(Mandatory)][string]$Path)

    $report = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    $ids = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($report.failed)) {
        $ids.Add("ws::pwsh::$name")
    }
    return [pscustomobject]@{ TestCount = [int]$report.total; FailureIds = $ids.ToArray() }
}

function ConvertTo-VersionParts {
    <#
    .SYNOPSIS
        版の文字列を [major, minor, patch] の整数へ分ける。

    .PARAMETER Text
        版の文字列（v26.13.0 や 24.1 など）。省略された桁は 0 にする。

    .OUTPUTS
        int の配列。読めなければ $null
    #>
    param([AllowEmptyString()][string]$Text = "")

    if ($Text.Trim() -notmatch '^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?') {
        return $null
    }
    return @(
        [int]$Matches[1],
        $(if ($Matches[2]) { [int]$Matches[2] } else { 0 }),
        $(if ($Matches[3]) { [int]$Matches[3] } else { 0 })
    )
}

function Compare-VersionParts {
    <#
    .SYNOPSIS
        版を比べる。

    .PARAMETER Left
        左の [major, minor, patch]。

    .PARAMETER Right
        右の [major, minor, patch]。

    .OUTPUTS
        int（Left が小さければ負、同じなら 0、大きければ正）
    #>
    param([int[]]$Left, [int[]]$Right)

    for ($i = 0; $i -lt 3; $i++) {
        if ($Left[$i] -ne $Right[$i]) {
            return $Left[$i] - $Right[$i]
        }
    }
    return 0
}

function Test-NodeEngineRange {
    <#
    .SYNOPSIS
        Node の版が package.json の engines.node を満たすかを返す。

    .DESCRIPTION
        npm の semver のうち、engines でよく使う形だけを読む:
          >=24 / >=24.1.0 / >24 / <27 / <=26 / =24.1.0 / 24 / 24.x / 24.1 / ^24.1.0 / ~24.1.0
        空白で並べると AND、|| で区切ると OR。

    .PARAMETER Version
        node -v の出力（v26.13.0）。

    .PARAMETER Range
        engines.node の値。

    .OUTPUTS
        bool。読めない形なら $null（読めないものを満たすと扱わない）
    #>
    param(
        [Parameter(Mandatory)][string]$Version,
        [Parameter(Mandatory)][string]$Range
    )

    $current = ConvertTo-VersionParts -Text $Version
    if ($null -eq $current) {
        return $null
    }

    foreach ($alternative in ($Range -split '\|\|')) {
        $satisfied = $true
        foreach ($token in ($alternative.Trim() -split '\s+')) {
            if ($token -notmatch '^(?<op>>=|<=|>|<|=|\^|~)?v?(?<major>\d+)(\.(?<minor>\d+|x|\*))?(\.(?<patch>\d+|x|\*))?$') {
                return $null
            }
            $op = $Matches["op"]
            $major = [int]$Matches["major"]
            $minorText = $Matches["minor"]
            $patchText = $Matches["patch"]
            $hasMinor = $minorText -match '^\d+$'
            $hasPatch = $patchText -match '^\d+$'
            $minor = if ($hasMinor) { [int]$minorText } else { 0 }
            $patch = if ($hasPatch) { [int]$patchText } else { 0 }
            $target = @($major, $minor, $patch)
            $difference = Compare-VersionParts -Left $current -Right $target

            # 上限つきの形（^ ~ と裸の 24 / 24.1）は、次の桁の手前までを満たす範囲にする。
            $ok = switch ($op) {
                ">=" { $difference -ge 0 }
                ">"  { $difference -gt 0 }
                "<=" { $difference -le 0 }
                "<"  { $difference -lt 0 }
                "^"  { $difference -ge 0 -and $current[0] -eq $major }
                "~"  { $difference -ge 0 -and $current[0] -eq $major -and (-not $hasMinor -or $current[1] -eq $minor) }
                default {
                    # 裸の版と = は、書かれた桁までの一致を見る。
                    $current[0] -eq $major -and
                        (-not $hasMinor -or $current[1] -eq $minor) -and
                        (-not $hasPatch -or $current[2] -eq $patch)
                }
            }
            if (-not $ok) {
                $satisfied = $false
                break
            }
        }
        if ($satisfied) {
            return $true
        }
    }
    return $false
}

function Read-KnownFailureId {
    <#
    .SYNOPSIS
        known-failures.json を読み、リポごとの既知の失敗の ID を返す。

    .DESCRIPTION
        形が違うときは例外にする。読めないファイルを「既知の失敗なし」と扱うと、
        解消済みの確認も新しい失敗の確認も意味がなくなるため。

    .PARAMETER Path
        known-failures.json のパス。

    .OUTPUTS
        hashtable（キーはリポの略号、値は ID の配列）
    #>
    param([Parameter(Mandatory)][string]$Path)

    $document = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
    $known = @{}
    foreach ($repo in @("l2", "c2", "v2", "ws")) {
        if (-not $document.ContainsKey($repo)) {
            throw "known-failures.json に $repo がありません"
        }
        $ids = [System.Collections.Generic.List[string]]::new()
        foreach ($item in @($document[$repo])) {
            if ($item -isnot [System.Collections.IDictionary] -or -not $item["id"]) {
                throw "known-failures.json の $repo に id のない項目があります"
            }
            if (-not ([string]$item["id"]).StartsWith("${repo}::")) {
                throw "known-failures.json の $repo に別のリポの ID があります: $($item['id'])"
            }
            $ids.Add([string]$item["id"])
        }
        $known[$repo] = $ids.ToArray()
    }
    return $known
}

function Compare-FailureSet {
    <#
    .SYNOPSIS
        今回の失敗と既知の失敗を比べる。

    .PARAMETER Actual
        今回の失敗の ID。

    .PARAMETER Known
        既知の失敗の ID。

    .OUTPUTS
        PSCustomObject。New（既知にない失敗）, Resolved（既知なのに失敗しなかったもの）, Expected（既知どおりの失敗）
    #>
    param(
        [AllowEmptyCollection()][string[]]$Actual = @(),
        [AllowEmptyCollection()][string[]]$Known = @()
    )

    $actualSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Actual))
    $knownSet = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Known))
    return [pscustomobject]@{
        New      = @($actualSet | Where-Object { -not $knownSet.Contains($_) } | Sort-Object)
        Resolved = @($knownSet | Where-Object { -not $actualSet.Contains($_) } | Sort-Object)
        Expected = @($actualSet | Where-Object { $knownSet.Contains($_) } | Sort-Object)
    }
}
