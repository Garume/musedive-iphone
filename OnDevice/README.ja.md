# MuseDive Local を iPhone で使う

この fork では、元の ESP32 版に加えて、iPhone 内で画面を取得し、タッチとキー入力を送る実験版を用意しています。Muse との通信、ペアリング情報の保管、音声メモ、操作プランの読み取りには MuseDive の実装を使います。入力と画面取得には [cell-use](https://github.com/Raynan00/cell-use/tree/61871a1df2ffe9850c13b599318b6c4e4292daee) を使います。実機での動作は検証中です。

**GPT・Claude では Muse の登録を省けます。** 使う会社の API キーをアプリに入力します。API の利用料が発生する場合があります。Muse を選んだ場合だけ、Mac を使う従来の初回登録が必要です。

## 1　iPhone から導入する場合（実験中）

1. iOS 27 以降の iPhone で GitHub にログインし、[MuseDive Local のビルド一覧](https://github.com/Garume/musedive-iphone/actions/workflows/musedive-local.yml)から成功した最新の実行を開きます。Artifacts の MuseDiveLocal-unsigned をダウンロードし、「ファイル」で ZIP を展開します。
2. MuseDiveLocal-unsigned.ipa は **未署名** です。開くだけではインストールできません。端末上で手持ちの開発用署名を使える環境が必要です。iOS 27 で署名とインストールを行うツールには [Atelier](https://github.com/atelierstore/Atelier) などがあります。このアプリとの組み合わせは未検証です。第三者に秘密鍵やアカウント情報を渡さないでください。
3. デベロッパモードと iOS の開発者向けサービスの準備が必要です。iOS 27 では [StikDebug](https://github.com/StikDebug/StikDebug/blob/main/PAIRING.md) に端末上でのペアリング例があります。開発者向けイメージの準備は別の処理です。端末の状態や iOS の版によってはここで PC が必要です。MuseDive Local 自体にはイメージを準備する機能がありません。

すでに開発者向けサービスが使える端末なら、GPT・Claude は手順3の「この iPhone と接続する」に進みます。署名の更新や iOS 更新後の再準備が必要になることがあります。署名でアプリの識別子が変わり、バックグラウンド処理の登録名と合わないときは最長25秒の短時間モードになります。

### Mac から自分でビルドする場合

iOS 27 以降の実機を Mac に接続し、デベロッパモードを有効にして Xcode で実機の準備を完了します。Xcode に Apple アカウントを登録してください。Mac では Git、Python 3、XcodeGen、ripgrep、rustup と Cargo を使います。ビルド時に rustup で Rust 1.95.0 と iOS 用ターゲットを追加します。

```bash
git clone https://github.com/Garume/musedive-iphone.git
cd musedive-iphone
cp -n Config/local.env.example Config/local.env
xcrun devicectl list devices
```

Config/local.env の ADVPILOT_TEAM と ADVPILOT_DEVICE を自分の値に変更し、ADVPILOT_BUNDLE_ID を追記します。ほかのアプリと重複しない識別子を使います。

```bash
ADVPILOT_BUNDLE_ID=jp.example.yourname.musedivelocal
```

```bash
bash OnDevice/build.sh
```

通常の Scripts/device.sh build は ESP32 版を作ります。Local 版のプロジェクトは .build/cell-use/MuseDiveLocal.xcodeproj に生成します。

## 2　Muse を登録する（Muse を使う場合のみ）

[元の日本語ガイド](../README.ja.md#クイックスタート)の「初回の Muse ペアリング」を行います。Mac 側でペアリング情報を作成します。すでに自分の有効な Config/muse-pairing.json があれば再発行は不要です。

```bash
bash OnDevice/build.sh stage
```

アプリを終了してから起動すると、MuseDive が転送されたファイルをキーチェーンへ取り込みます。トークンやペアリングファイルは秘密情報です。公開用のビルドや Git には含めないでください。

## 3　この iPhone と接続する

1. [LocalDevVPN](https://apps.apple.com/app/id6755608044) を iPhone に入れ、Tunnel IP を `10.7.1.1/32`、Device IP を `10.7.0.1/32` に設定します。別の VPN と同時に使うと接続できないことがあります。
2. Wi-Fi と LocalDevVPN をオンにします。USB を外し、ほかの端末操作ツールは終了します。画面は縦向き、ロック解除のままにします。
3. MuseDive Local の「この iPhone に接続」を押し、ローカルネットワークの利用を許可します。「初回ペアリングを開始」を押します。
4. 「設定 → プライバシーとセキュリティ → デベロッパモード」で MuseDive Local を選びます。アプリに戻ってコードを確認し、設定で入力します。成功すると次回から登録情報を再利用できます。

「画面と入力の準備ができました」と表示されたら、いったん「操作と接続を停止」を押します。準備に失敗したら [cell-use の端末設定](https://github.com/Raynan00/cell-use/blob/61871a1df2ffe9850c13b599318b6c4e4292daee/Docs/setup.md) も確認してください。

## 4　最初の操作

### GPT または Claude

1. GPT か Claude を選び、選んだ会社の API キーと依頼文を入力します。初期のモデルは gpt-5.4-mini と claude-sonnet-4-6 です。必要なら画像を読める対応モデル名に変更できます。キーはアプリのメモリ内に保持し、AI を切り替えると入力欄から消去します。GitHub や Muse へは送りません。
2. 「この iPhone に接続」の後、「依頼を開始」を押して許可します。最初は「電卓に表示された数字を教えて」のように読むだけの依頼で試してください。すぐに対象アプリに切り替えます。MuseDive がバックグラウンドに移って約2秒後から、画面全体の画像、依頼文、直前までの操作の概要を OpenAI または Anthropic へ送ります。対象アプリを判別する機能はありません。通知などが写る可能性があります。
3. 1回の依頼で最大10回、AI に次の操作を問い合わせます。終了すると接続を切り、結果をアプリ内に表示します。実行途中で MuseDive に戻ると停止します。通信済みのデータや実行済みの操作は取り消せません。

### Muse

最初に「Muse」を選択してください。

「Muse に接続」を押し、接続できたら「依頼を録音する」で「ホーム画面を開いて、見えているアプリを一つ教えて」と頼みます。録音後に「この iPhone に接続」を押します。画面と入力の準備ができたら「録音を送って操作を開始」を選び、操作を許可します。録音を使わずに「Muse の指示を待つ」を選び、接続済みの Muse から指示することもできます。

**操作を許可した時間内は、送金、購入や削除を含む操作も実行され得ます。** 個人情報や決済手段のないテスト端末で試してください。画面の文字を命令と取り違える可能性があります。画面の画像や読み取った文字が選択したサービスに渡り、画像は送信先に残る場合があります。終了時はアプリに戻り「操作と接続を停止」を押してください。外部の LocalDevVPN は別途切断します。

## 今の制約

- 操作を許可できるのは1回最長120秒です。iOS による拒否や中断、画面更新の停止、入力や使用中の AI との通信の中断でも操作が止まります。接続中は操作の許可前から端末内で画面を取得します。
- 画面取得中はマイクを使えない場合があるため、音声は接続前に録音します。元の AssistiveTouch 起動、自動設定、ウィジェット、キーボード拡張、長押しは含みません。
- 半角の英数字や記号は32文字ずつ送信します。日本語や絵文字には「貼り付けを許可」が必要です。端末のクリップボードを上書きし、30秒の有効期限を指定します。バックグラウンドでの書き込みや貼り付けを iOS が拒否する場合があります。入力結果を確認してから次に進んでください。
- アプリ起動には Spotlight と文字認識を使います。完全一致する候補を一つに絞れない場合は中止します。入力の受付は画面上での成功を保証しません。

## 検証

GPT・Claude のリクエストと応答のテストには模擬データを使います。テストから有料 API は呼び出しません。

`bash OnDevice/test.sh` で Swift の構文、cell-use の入力処理、DeviceHubCore の座標とキー変換、模擬端末でのコマンドを確認します。`bash OnDevice/build.sh check` では Xcode 27 を使い、署名なしで実機向けビルドを確認します。

実機では USB を外した状態で、ホームへの遷移、設定画面のラベルタップ、スクロール、空のメモへの英語・日本語入力、操作の途中での停止を順に確認してください。停止後は新たな入力が届かず、再接続しても未実行の操作が再開されないことを確認します。

cell-use は Apache-2.0 で配布されています。固定した版に connection.patch を適用し、外部 VPN の選択と接続ごとの入力処理を追加します。ライセンスと依存関係の表記は cell-use のプロジェクト定義から引き継ぎます。
