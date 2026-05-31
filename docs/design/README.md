# 設計ドキュメント index

> v0.1 (2026-03-04) — 実装着手前の初版。実装が進んだら都度改訂する。

---

## ドキュメント一覧

| ファイル | 対象 | 内容 |
|---------|------|------|
| [system.md](system.md) | システム全体 | サービス間インターフェース・イベント契約・横断的関心事 |
| [lab-lounge.md](lab-lounge.md) | Lab Lounge | 会話パイプライン・ルーター・短期記憶・フォールバック |
| [coral-chronicle.md](coral-chronicle.md) | Coral Chronicle | RAW store・Derivers・検索 API・コメントスキーマ |
| [nautilus-v2.md](nautilus-v2.md) | Nautilus V2 | リアルタイム分析・モデレーション・HUD・事後分析 |

## 読む順序

```mermaid
flowchart TD
    SYS["system.md<br/>まずここ（全員が前提とするインターフェース定義）"]
    SYS --> LL["lab-lounge.md"]
    SYS --> CC["coral-chronicle.md"]
    SYS --> NV["nautilus-v2.md"]
```

## 設計の改訂ルール

- **Breaking change**（イベント型の削除・必須フィールドの変更など）は `system.md` を先に更新し、影響サービスの設計も同じ PR で修正する。
- **Additive change**（新イベント型の追加・optional フィールドの追加）は後方互換として各サービス設計のみ更新する。
- 未決事項は `**TBD**` で明示し、決定次第インラインで更新する。
