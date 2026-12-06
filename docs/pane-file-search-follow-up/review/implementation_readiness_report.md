# 第9段階 実装準備テスト

対象: ../design_draft.md 140行〜（1〜139行を仕様として読む）。

## 実装準備（egm-implementation-readiness）判定: 不合格

### Blocker
1. 既存の寿命管理（`state.didSet`、`searchingPaneIDs`、`paneSearches`、`open/close/visiblePaneSearch`）の置き換えが未記述。解放と非表示の検知を1か所の同期点（`state.didSet` で参照中・表示中のページ集合を再計算）にし、`PaneSearchPageStore` の API をシグネチャで書く。`isPaneSearching` の新しい意味を定義する。
2. `TabState` の型変更と `encode(to:)`、`currentSearchPageID` の CodingKeys/Equatable、重複の畳み込み範囲（後方末尾と現在地、前方の向き）、`PaneState` の互換アクセサ、ペインセット保存時の扱いが未定。擬似コードと具体例を書く。
3. ファイル境界が不完全（`PaneInputRouter`、`QuadFinderApp`、`FinderBasics`、`FinderInteractionModels`、`NativeFileDragBridge`、対象関数名、テストファイル、`[URL]` 前提の既存テスト）。
4. 走査とページの結び付け（待機要求のページが外れた場合、タブ移動時のキュー、同じページの再検索での旧通知＝走査IDが必要）、終了状態の型、解放済みフラグ、状態の置き場所が未定。

### Major
5. 照合後の再確認条件がペインID依存。フォルダ用 `Action`、`propagateLinks: false`、`navigate` の条件変更。
6. 並べ替えの方式（`KeyPathComparator` では欠損末尾と到着順を表せない）、マージ手順、種類とサイズの比較キー、選択の型、`primaryAction`、列幅の保持。
7. サイズ列が現行と矛盾: `NativeFileMetadataText.size` はパッケージのサイズを表示する。リンクのサイズ、空欄と「—」、読み取るキー、行モデルのフィールドを確定する。
8. 固定の付加量の仮値、`phys_footprint` の取得場所、検証用データの作り方。
9. 段階ごとのビルド可能性と確認点。
10. テスト計画にファイル、前提、期待値がない。上限と時計を注入できるようにする。
11. 下書きと結果ページの検索欄、「閉じる」の分岐、タブラベル、ディレクトリ監視。

### Nit
12. 閉じたペインの復元とタブ複製で共通の `strippingSearchPoints()` を使う。
13. 取り出し時に現在地が検索ページなら `.search` として積む。
14. README/STATUS の記載内容と画面での確認項目。

## コードベース照合（egm-codebase-details）判定: 要修正

確認できた主張: 履歴の型と委譲、挙げた関数の実在、走査1件・待機1件、フォルダ名一致の追加点、1.12.0（40）、`scripts/build_app.sh`。

### Blocker
- B1: 「フォルダとパッケージは通常一覧と同じく空欄」は誤り。`NativeFileMetadataText.size` はパッケージを表示し（NativeFileTableView.swift:13-16）、一覧は `totalFileSize` か集計で求める（FileSystemService.swift:130-164）。欠損は「—」。
- B2: `PaneSetStore.save` と `closePane` がメモリ上に検索の地点を残す（PaneSetStore.swift:28-41、WorkspaceStore.swift:331, 830-842）。

### Major
- M1: 検索表示中の判定と自動終了（`state.didSet`、`PaneView.onDisappear`）の置き換えと、全利用箇所（WorkspaceStore、FinderBasics、FinderInteractionModels、PaneView、QuadFinderApp、PaneInputRouter）。
- M2: 検索欄がファーストレスポンダのため ⌘[ / ⌘] が通らない（QuadFinderApp.swift:159-183）。
- M3: `navigate` の `currentURL != url` と `PaneView.swift:140` の分岐の変更。
- M4: 検索ページから離れる経路（最近使った項目、サイドバー、パンくず、フォルダを選択、別ペインで開く、連動）と連動の抑止条件、選択の連動。
- M5: 最大化で隠れたペインの扱い（PaneGridView.swift:11、PaneView.swift:86-89）。
- M6: `destinationCandidates` が検索ページ表示中のペインの起点を転送先にする（WorkspaceStore.swift:813-823）。
- M7: 複製は `transferTab(copy: true)` だけ。移動先で元のアクティブタブが非表示になる。
- M8: 保存時の重複統合で現在地との重複が残る。
- M9: `MemoryWorkspacePersistence` はエンコードしない。`currentSearchPageID` による `==` の変化、既存テスト（WorkspaceStateTests.swift:11-53、Phase2Tests.swift:108-154）。
- M10: シンボリックリンクとパッケージの行の種類、サイズ、種類名。

### Nit・再利用
日付書式 `NativeFileMetadataText.dateFormatter`、種類名の前例（FinderInteractionModels.swift:456）、列のキーは `scanner.keys` に足さず一致後に個別に読む、「場所」は `folder.prefix` から、`validate(.open)` の流用、通常一覧のソートとの違い（4段階、欠損は昇順で先頭）、列幅の保存、`.id(origin)` をページIDへ、タブラベル、新規タブ、取り出しはアクティブタブだけ、旧文言の実際の形、推定量に含まれない項目。
