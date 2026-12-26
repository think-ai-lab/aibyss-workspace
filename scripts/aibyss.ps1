#Requires -Version 7.5

<#
.SYNOPSIS
    A.I.byss Suite — オーケストレーターファサード（港の制御卓）。

.DESCRIPTION
    サービス全体（Redis / VOICEVOX / C2 / V2）の起動・停止・状態確認・観測レポート生成を
    1 コマンドで行うためのファサードスクリプト。サブコマンドごとに専用スクリプト
    （start-services.ps1 / stop-services.ps1 / status.ps1 / observe.ps1）へ処理を委譲する。

    引数無しで実行すると色付き要約ヘルプを表示する。
    パラメータ詳細や全例を見るには `.\aibyss.ps1 -Detailed` で Get-Help -Full に降りる。

.PARAMETER Command
    実行するサブコマンド。start / stop / status / observe のいずれか。
    省略時はヘルプを表示して終了する。

.PARAMETER Mode
    サービスのモード。dev（開発用: c2-dev.db / aibyss:events-dev / port 8101）
    または prod（本番用: c2.db / aibyss:events / port 8100）。既定値: dev

.PARAMETER NoVoicevox
    start サブコマンド用。VOICEVOX を起動しない（既に他経路で起動済みの場合に指定）。

.PARAMETER Irodori
    start サブコマンド用。irodori-TTS サイドカー（GPU、port 18080、音声クローン / VoiceDesign）も
    起動する。既定では起動しない（GPU 専有 + モデルロード時間があるため opt-in）。

.PARAMETER DryRun
    start サブコマンド用。窓を開かず docker の状態も変えずに、何をするかと判定だけを表示する。

.PARAMETER StopRedis
    stop サブコマンド用。Redis コンテナも停止する。既定では Redis は他用途のために残す。

.PARAMETER Since
    observe サブコマンド用。観測対象の時間範囲。既定値: 30m（直近 30 分）。

.PARAMETER Output
    observe サブコマンド用。レポートの出力先パス。空なら observe.py のデフォルト挙動に従う。

.PARAMETER Project
    observe サブコマンド用。LangSmith プロジェクト名のフィルタ。

.PARAMETER Help
    サマリヘルプを表示して終了する。サブコマンド指定後でも有効（例: .\aibyss.ps1 start -Help）。

.PARAMETER Detailed
    Get-Help -Full の出力（全パラメータ・全例）を表示して終了する。
    -Help と併用しなくても、単独で `.\aibyss.ps1 -Detailed` として呼べる。

.EXAMPLE
    .\aibyss.ps1 start
    dev モードでバックエンドサービス一式を起動する（既定モード）。

.EXAMPLE
    .\aibyss.ps1 start prod
    prod モードで起動する（c2.db / port 8100）。

.EXAMPLE
    .\aibyss.ps1 start prod -NoVoicevox
    VOICEVOX を別途起動済みの場合、それをスキップして起動する。

.EXAMPLE
    .\aibyss.ps1 start dev -Irodori
    irodori-TTS サイドカー（音声クローン / VoiceDesign）も含めて起動する。

.EXAMPLE
    .\aibyss.ps1 start -DryRun
    何も変えずに、起動の手順と判定だけを確かめる。

.EXAMPLE
    .\aibyss.ps1 stop
    C2 / V2 / VOICEVOX を停止する。Redis は他用途のため残す。

.EXAMPLE
    .\aibyss.ps1 stop -StopRedis
    Redis コンテナも含めて全停止する。

.EXAMPLE
    .\aibyss.ps1 status
    各サービスの稼働状態を一覧表示する。

.EXAMPLE
    .\aibyss.ps1 observe prod -Since 2h
    prod モードの直近 2 時間の観測レポートを生成する。

.NOTES
    【サービスとモード】
      dev モード : c2-dev.db / aibyss:events-dev / port 8101（本番と分離）
      prod モード: c2.db / aibyss:events / port 8100（本番運用）

    【L2 (run_loop) は手動起動】
      run_loop は対話的（マイク入力受付）なため、ユーザーが意図して起動する。
      このファサードは L2 以外のバックエンドサービスを準備する役割を担う。

    【終了コード】
      start と stop は成否を終了コードで返す（0 = 成功 / 1 = 失敗あり）。
      observe は observe.py の終了コードを返す（0 = レポートを書けた / 1 = LangSmith の記録を取れなかった）。
      status は表示だけで、成否を終了コードでは返さない。

    【dev と prod の切り替え】
      先に stop で止める。V2 は dev と prod で同じポートを使うので、別のモードの V2 が残っていると start が失敗する。
      L2 は stop では止まらない。先に L2 の窓を Ctrl+C で止める。

.LINK
    start-services.ps1
.LINK
    stop-services.ps1
.LINK
    status.ps1
.LINK
    observe.ps1
#>

param(
    # サブコマンド: 省略時はヘルプを表示する。
    # WHY: Mandatory=$true にすると引数無し実行時に PowerShell が
    #      標準プロンプトを出してしまい、CLI として「壊れている」印象を与える。
    #      代わりに既定値 "" を許容し、後段で空文字判定してヘルプ分岐する。
    [Parameter(Position = 0)]
    [ValidateSet("start", "stop", "status", "observe")]
    [string]$Command = "",

    [Parameter(Position = 1)]
    [ValidateSet("dev", "prod")]
    [string]$Mode = "dev",

    # start サブコマンド用
    [switch]$NoVoicevox,
    [switch]$Irodori,
    [switch]$DryRun,

    # stop サブコマンド用
    [switch]$StopRedis,

    # observe サブコマンド用
    [string]$Since = "30m",
    [string]$Output = "",
    [string]$Project = "",

    # ヘルプ表示用スイッチ（サブコマンド指定後にも呼べる）
    [switch]$Help,
    [switch]$Detailed
)

$ErrorActionPreference = "Stop"
$ScriptDir = $PSScriptRoot

# ──────────────────────────────────────────────────────────────
# Show-AibyssHelp: 引数無し / -Help 指定時に呼ばれる色付き要約ヘルプ
# ──────────────────────────────────────────────────────────────
function Show-AibyssHelp {
    <#
    .SYNOPSIS
        aibyss.ps1 のサブコマンド一覧を色付きで整形表示する。
    .DESCRIPTION
        引数無し実行 / -Help 指定時に呼ばれる。-Detailed なら Get-Help -Full を呼ぶ。
        色付き要約版を提供することで、初見ユーザーが「何ができるか」を 3 秒で把握できることを狙う。

        メンテ注記: ファイル先頭のコメントベースヘルプの .EXAMPLE ブロックを更新する時は、
        本関数の「例:」セクションも揃えること（情報源の二重管理を避けるため、
        将来的には Get-Help -Examples からの取得に進化させる余地あり）。
    #>
    Write-Host ""
    Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    Write-Host " A.I.byss Suite — 港の制御卓" -ForegroundColor Cyan
    Write-Host "════════════════════════════════════════════════════════════" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "使い方:" -ForegroundColor Yellow
    Write-Host "  .\aibyss.ps1 <command> [<mode>] [options]"
    Write-Host ""
    Write-Host "コマンド:" -ForegroundColor Yellow
    Write-Host "  start    " -ForegroundColor Green -NoNewline
    Write-Host ": 港から船を出す（Redis / VOICEVOX / C2 / V2 を起動）"
    Write-Host "  stop     " -ForegroundColor Green -NoNewline
    Write-Host ": 港を静める（C2 / V2 / VOICEVOX を停止。Redis は残す）"
    Write-Host "  status   " -ForegroundColor Green -NoNewline
    Write-Host ": 海図を見る（各サービスの稼働状態を表示）"
    Write-Host "  observe  " -ForegroundColor Green -NoNewline
    Write-Host ": 航海日誌を編む（観測レポートを生成）"
    Write-Host ""
    Write-Host "モード:" -ForegroundColor Yellow
    Write-Host "  dev    : 開発用（c2-dev.db / aibyss:events-dev / port 8101）"
    Write-Host "  prod   : 本番用（c2.db / aibyss:events / port 8100）"
    Write-Host ""
    Write-Host "例:" -ForegroundColor Yellow
    Write-Host "  .\aibyss.ps1 start                   " -NoNewline; Write-Host "# dev で起動（既定）" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 start prod              " -NoNewline; Write-Host "# prod で起動" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 start prod -NoVoicevox  " -NoNewline; Write-Host "# VOICEVOX を起動済みなら省略" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 start dev -Irodori      " -NoNewline; Write-Host "# irodori-TTS サイドカーも起動 (GPU)" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 start -DryRun           " -NoNewline; Write-Host "# 何も変えずに手順と判定だけを表示" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 stop                    " -NoNewline; Write-Host "# 全停止（Redis は残る）" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 stop -StopRedis         " -NoNewline; Write-Host "# Redis も停止" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 status                  " -NoNewline; Write-Host "# 稼働状態を表示" -ForegroundColor Gray
    Write-Host "  .\aibyss.ps1 observe prod -Since 2h  " -NoNewline; Write-Host "# 直近 2 時間の観測レポート" -ForegroundColor Gray
    Write-Host ""
    Write-Host "詳細:" -ForegroundColor Yellow
    Write-Host "  .\aibyss.ps1 -Detailed   " -NoNewline; Write-Host "# Get-Help -Full（パラメータ詳細・全例）" -ForegroundColor Gray
    Write-Host ""
    Write-Host "── L2 (会話ランタイム) は別途手動起動。深海への入口は対話的なため。──" -ForegroundColor Gray
    Write-Host ""
}

# ──────────────────────────────────────────────────────────────
# 引数無し / -Help / -Detailed 指定時はヘルプを表示して終了
# WHY: $Command が "" のままだと switch では何も実行されないが、
#      明示的に分岐して -Detailed フラグも処理することで意図を明確化する。
#      また、サブコマンド指定 + -Help（例: aibyss start -Help）にも対応する。
# ──────────────────────────────────────────────────────────────
if ([string]::IsNullOrEmpty($Command) -or $Help -or $Detailed) {
    if ($Detailed) {
        Get-Help $PSCommandPath -Full | Out-Host
    } else {
        Show-AibyssHelp
    }
    return
}

switch ($Command) {
    "start" {
        & "$ScriptDir\start-services.ps1" -Mode $Mode -NoVoicevox:$NoVoicevox -Irodori:$Irodori -DryRun:$DryRun
        # WHY: これがないと起動に失敗してもこのスクリプトは exit 0 で終わり、呼び出し元から失敗が見えない。
        exit $LASTEXITCODE
    }
    "stop" {
        & "$ScriptDir\stop-services.ps1" -StopRedis:$StopRedis
        # WHY: start と同じく、止められなかったことを呼び出し元から見えるようにする。
        exit $LASTEXITCODE
    }
    "status" {
        & "$ScriptDir\status.ps1"
    }
    "observe" {
        & "$ScriptDir\observe.ps1" -Mode $Mode -Since $Since -Output $Output -Project $Project
        # WHY: 記録を取れなかったレポートを、呼び出し元が成功と読まないようにする。
        exit $LASTEXITCODE
    }
}
