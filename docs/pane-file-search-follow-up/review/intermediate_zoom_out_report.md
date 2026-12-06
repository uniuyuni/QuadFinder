# 第8段階 中間ズームアウト

判定: 条件付き承認（Blocker 0、Major 1、Nit 8）。前回の Major 4件はすべて解決。改訂による過剰設計や範囲の拡大はない。

## 指摘と対応

| 指摘 | 対応 |
| --- | --- |
| Major 1: アクティブなタブを別ペインへ移すと、表示中のページの集合が変わらず中断が起きない。`latestHiddenPerPane` の持ち主が不明 | 表示中を `[paneID: PaneSearchPageID]` で渡し、ペインが変わったページも「外れた」とみなす。直前の非表示ページはストアが求め、引数を削除した |
| Nit 1: 時計の注入と `hiddenSince` の型の不一致 | 単調増加の `hiddenOrder` にし、時計の注入を削除 |
| Nit 2: `arrival` と `location` が冗長 | 両方削除。到着順は `rows` の添字、場所は `relativePath` から求める |
| Nit 3: `LegacyTab` は `DragTreeTests.swift` にある | 参照先を修正 |
| Nit 4: 直接書き換えるのは4か所。`record` 引数は不要 | 手順3の列挙を修正、`record` を削除、`PaneState` の setter を読み取り専用に |
| Nit 5: `move` で「進む」を捨てる規則 | 本文に追記 |
| Nit 6: 連動しなかった通知は新しい文言 | 新しい文言と明記し、手順5に追加 |
| Nit 7: 中断時の件数の意味 | 読めなかったフォルダの数とし、スキャナーが中断時も返すと追記 |
| Nit 8: 確認待ちの点をヘッダーに明記 | 「段階」に記載 |

`NativeFileDragBridge.swift` は述語を参照しないため、手順4の確認対象から外した。
