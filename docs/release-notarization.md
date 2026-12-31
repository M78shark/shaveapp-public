# ShaveApp 配布・公証（Notarization）手順書

不特定多数の Mac ユーザーへ Gatekeeper 警告なしで配布するための **Developer ID Application 署名＋Apple 公証＋ステープル** 手順です。

## 前提（1回だけ行う準備）

1. **Apple Developer Program に加入する**
   - 個人アカウントで問題ありません（年額サブスクリプション）。
2. **「Developer ID Application」証明書を発行し、Mac のキーチェーンに登録する**
   - Xcode → `Settings` → `Accounts` → `Manage Certificates...` → `+` → `Developer ID Application`（または Apple Developer ポータルで発行）。
   - 登録後、ターミナルで証明書名を確認できます（秘密鍵やパスワードは表示されません）：
     ```bash
     security find-identity -v -p codesigning
     ```
     出力例: `"Developer ID Application: Your Name (TEAMID)"`
3. **公証用資格情報を Mac のキーチェーンに保存する（チャットや Git には絶対に貼らない）**
   - Apple Account の管理画面で「アプリ用パスワード」を1つ発行し、次のコマンドで `shaveapp-notary` プロファイルとして保存します：
     ```bash
     xcrun notarytool store-credentials "shaveapp-notary" \
       --apple-id "YOUR_APPLE_ID" \
       --team-id "YOUR_TEAM_ID" \
       --password "YOUR_APP_SPECIFIC_PASSWORD"
     ```

## 配布用 DMG を作成する（毎回1コマンド）

```bash
cd /path/to/shaveapp
SHAVEAPP_SIGNING_IDENTITY="Developer ID Application: Your Name (TEAMID)" \
SHAVEAPP_NOTARY_PROFILE="shaveapp-notary" \
bash release_notarize.sh
```

完了すると `dist/ShaveApp.dmg` に対して以下がすべて自動実行されます：

1. Hardened Runtime（`--options runtime`）＋セキュアタイムスタンプ（`--timestamp`）付きで `ShaveApp.app` をビルド・署名
2. `ShaveApp.app`・`Applications` ショートカット・`ShaveAppマニュアル.html` を含む `dist/ShaveApp.dmg` を作成・署名
3. Apple 公証サービスへ提出して完了待機（`notarytool submit --wait`）
4. 公証チケットを DMG へ埋め込み・検証（`stapler staple` / `validate`）
5. Gatekeeper 判定チェック（`spctl --assess`）

## 配布前のチェックポイント

- **`CFBundleIdentifier` の確認**：現在の `Info.plist` は `local.shaveapp.app` です。一般公開する前に独自リバースドメイン（例: `com.yourname.shaveapp`）へ確定しておくと、将来の自動アップデートや TCC 権限（マイク・アクセシビリティ）引き継ぎが安定します。**一度公開したら変更しないでください。**
- **ビルド環境**：この Mac にはすでに `notarytool` と `stapler` が導入済みです。
- **秘密情報の管理**：`dist/` や `*.dmg` は `.gitignore` 済みです。証明書・アプリ用パスワードは GitHub へ絶対にコミットしないでください。
