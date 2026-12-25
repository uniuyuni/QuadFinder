# Components

共用する部品の一覧です。まだ一部だけを載せています。

- `Sources/QuadFinder/UserLocations.swift` — `UserLocations`: Application Support の場所（`applicationSupport`）とごみ箱への移動（`trashItem(at:)`）。テスト中は一時フォルダに切り替わり、テストプロセスの終了時に削除される。これらに書き込むコードは必ずここを通す。
