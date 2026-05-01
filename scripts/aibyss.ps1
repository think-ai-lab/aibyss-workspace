# ──────────────────────────────────────────────────────────────
# A.I.byss Suite — オーケストレーターファサード
# ──────────────────────────────────────────────────────────────
# サービス全体 (Redis / VOICEVOX / C2 / V2) の起動・停止・状態確認を
# 1 コマンドで行うためのファサードスクリプト。
#
# 【サービスとモード】
#   dev モード: c2-dev.db / aibyss:events-dev / port 8101 (本番と分離)
#   prod モード: c2.db / aibyss:events / port 8100 (本番運用)
#
# 【L2 (run_loop) は手動起動】
#   run_loop は対話的 (マイク入力受付) なため、ユーザーが意図して起動する。
#   このファサードは L2 以外のバックエンドサービスを準備する役割を担う。
#
# 使い方:
#   .\aibyss.ps1 start           # dev モードで起動 (デフォルト)
#   .\aibyss.ps1 start dev       # 明示的に dev
#   .\aibyss.ps1 start prod      # prod モードで起動
#   .\aibyss.ps1 start prod -NoVoicevox  # VOICEVOX を起動しない (既に起動済みの場合)
#   .\aibyss.ps1 stop            # 全サービス停止 (Redis は残る)
#   .\aibyss.ps1 stop -StopRedis # Redis も停止
#   .\aibyss.ps1 status          # 各サービスの稼働状態を表示
#   .\aibyss.ps1 observe         # 観測レポート生成 (dev, 直近 30 分)
#   .\aibyss.ps1 observe prod -Since 2h  # prod, 直近 2 時間
# ──────────────────────────────────────────────────────────────

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet("start", "stop", "status", "observe")]
    [string]$Command,

    [Parameter(Position = 1)]
    [ValidateSet("dev", "prod")]
    [string]$Mode = "dev",

    # start サブコマンド用
    [switch]$NoVoicevox,

    # stop サブコマンド用
    [switch]$StopRedis,

    # observe サブコマンド用
    [string]$Since = "30m",
    [string]$Output = "",
    [string]$Project = ""
)

$ErrorActionPreference = "Stop"
$ScriptDir = $PSScriptRoot

switch ($Command) {
    "start" {
        & "$ScriptDir\start-services.ps1" -Mode $Mode -NoVoicevox:$NoVoicevox
    }
    "stop" {
        & "$ScriptDir\stop-services.ps1" -StopRedis:$StopRedis
    }
    "status" {
        & "$ScriptDir\status.ps1"
    }
    "observe" {
        & "$ScriptDir\observe.ps1" -Mode $Mode -Since $Since -Output $Output -Project $Project
    }
}
