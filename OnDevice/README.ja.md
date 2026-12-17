# MuseDive Local を iPhone で使う

この fork では、元の ESP32 版に加えて、iPhone 内で画面を取得し、タッチとキー入力を送る実験版を用意しています。Muse との通信、ペアリング情報の保管、音声メモ、操作プランの読み取りには MuseDive の実装を使います。入力と画面取得には [cell-use](https://github.com/Raynan00/cell-use/tree/61871a1df2ffe9850c13b599318b6c4e4292daee) を使います。実機での動作は検証中です。

**GPT・Claude では Muse の登録を省けます。** GPT は ChatGPT の契約枠で使うため API キーは不要です。Claude は Anthropic の API キーを入力し、API の利用料が発生する場合があります。Muse を選んだ場合だけ、Mac を使う従来の初回登録が必要です。

## 1　iPhone から導入する場合（実機での一連の動作は未検証）

この Local 版は **iOS 27 以降** が対象です。iPhone だけでアプリを入れる方法はありますが、インストールと画面・入力サービスの準備は別です。まだ「新品の端末から PC なしですべて完了できる」とは確認できていません。

### 最初に接続用アプリを確認

2026-12-17 時点で [LocalDevVPN の作者](https://github.com/jkcoxson/LocalDevVPN#download)は App Store からの削除を案内しています。以前入手した人は App Store の購入履歴から再ダウンロードできます。**この版の MuseDive Local の操作機能は LocalDevVPN が必要です。** 新規入手できない場合は、下のインストールだけを済ませても端末操作は始められません。ChatGPT へのログインとモデル取得は接続用アプリなしでも試せます。

WireGuard は siboot のインストールには使えますが、MuseDive Local 側には WireGuard の受信処理をまだ実装していません。そのまま代わりには使えません。LocalDevVPN を自分で署名する場合は VPN 用権限が必要で、作者は有料 Apple Developer アカウントが必要と案内しています。

### アプリを入れる

1. **ファイルを取得する。** iPhone の Safari で GitHub にログインし、[ビルド一覧](https://github.com/Garume/musedive-iphone/actions/workflows/musedive-local.yml)から成功した最新の実行を開きます。Artifacts の **MuseDiveLocal-unsigned** を保存し、「ファイル」で ZIP を展開します。中の **MuseDiveLocal-unsigned.ipa** を使います。未署名なので、タップするだけでは入りません。
2. **端末上のインストーラーを準備する。** すでに SideStore 等があれば、その IPA 追加機能を使います。何もない場合は iOS 27 向けの [siboot 公式手順](https://github.com/FrizzleM/siboot#how-to-use-it)で a-Shell / a-Shell mini と WireGuard を準備します。公式 README のインストール行を a-Shell で実行し、画面に従ってデベロッパモード・WireGuard の Loopback 設定・初回ペアリングを行います。Apple アカウントで自分のアプリに署名する方式です。認証情報はチャットへ送らず、入手元を確認したツール内で入力します。
3. **IPA を選んでインストールする。** siboot の Install で「ファイル」から上の IPA を選びます。署名してインストールしたら、「設定 → 一般 → VPN とデバイス管理」で自分の開発者を信頼し、MuseDive Local を起動します。無料 Apple アカウントの場合、署名は7日ごとに更新が必要です。siboot の My apps から更新できます。siboot とこの IPA の組み合わせは実機未検証です。
4. **画面・入力の準備をする。** LocalDevVPN を使える場合は下の「この iPhone と接続する」に進みます。開発者向けイメージの準備で停止する場合は、現状は Xcode 等での実機準備が別途必要です。MuseDive Local にそのイメージを準備する機能はまだありません。

署名でアプリの識別子が変わり、バックグラウンド処理の登録名と合わないときは最長25秒の短時間モードになります。iOS の都合でさらに短く止まる場合もあります。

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

1. 以前入手済みの LocalDevVPN を開き、Tunnel IP を `10.7.1.1/32`、Device IP を `10.7.0.1/32` に設定します。別の VPN と同時に使うと接続できないことがあります。
2. Wi-Fi と LocalDevVPN をオンにします。USB を外し、ほかの端末操作ツールは終了します。画面は縦向き、ロック解除のままにします。
3. MuseDive Local の「この iPhone に接続」を押し、ローカルネットワークの利用を許可します。「初回ペアリングを開始」を押します。
4. 「設定 → プライバシーとセキュリティ → デベロッパモード」で MuseDive Local を選びます。アプリに戻ってコードを確認し、設定で入力します。成功すると次回から登録情報を再利用できます。

「画面と入力の準備ができました」と表示されたら、いったん「操作と接続を停止」を押します。準備に失敗したら [cell-use の端末設定](https://github.com/Raynan00/cell-use/blob/61871a1df2ffe9850c13b599318b6c4e4292daee/Docs/setup.md) も確認してください。

## 4　最初の操作

### GPT または Claude

1. **GPT は「ChatGPT で続ける」を押します。** OpenAI の公式ログイン画面で自分のアカウントにログインし、このアプリが ChatGPT の契約枠を使うことを許可します。アプリに戻ると使えるモデルを読み込みます。モデルを選び、依頼文を入力します。API キーの入力や別の API 課金設定はありません。追加クレジットの購入もアプリは自動では行いません。利用枠と利用の許可は ChatGPT 側の設定に従います。ログイン情報はこの端末のキーチェーンに保存します。次の起動時は「モデル一覧を更新」を押してください。別のアカウント・ワークスペースは追加ボタンで登録します。**Claude は API キーと画像を読めるモデル名を入力します。** 初期値は claude-sonnet-4-6 です。Claude のキーはメモリ内に保持し、AI を切り替えると消去します。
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

ChatGPT の戻り先・アカウント照合・利用許可・モデル一覧・完了イベントまで待つ処理と、Claude の応答には模擬データを使います。Apple 環境では架空の署名済みデータで RSA 署名検証と改ざん拒否も確認します。テストから有料 API や実アカウントには接続しません。ログイン画面からの復帰、鍵の保存・更新、実際の契約枠での応答、端末操作を通した動作は実機確認が必要です。

`bash OnDevice/test.sh` で Swift の構文、cell-use の入力処理、DeviceHubCore の座標とキー変換、模擬端末でのコマンドを確認します。`bash OnDevice/build.sh check` では Xcode 27 を使い、署名なしで実機向けビルドを確認します。

実機では USB を外した状態で、ホームへの遷移、設定画面のラベルタップ、スクロール、空のメモへの英語・日本語入力、操作の途中での停止を順に確認してください。停止後は新たな入力が届かず、再接続しても未実行の操作が再開されないことを確認します。

cell-use は Apache-2.0 で配布されています。固定した版に connection.patch を適用し、外部 VPN の選択と接続ごとの入力処理を追加します。ライセンスと依存関係の表記は cell-use のプロジェクト定義から引き継ぎます。

## ChatGPT 接続の仕様

[OpenAI の公開アプリ向けの公式ログイン手順](https://developers.openai.com/siwc/token-sharing-open-source/sign-in)に合わせています。初回にクライアントを登録し、以降は同じ登録を再利用します。本人確認の署名・発行元・宛先・期限・使い捨て値を確認し、アカウントごとの登録と認証情報を保存します。更新は同時実行せず、更新結果が不明なときは再ログインを求めます。ログアウト時はサーバー側の解除を試み、確認できなければ画面にその旨を表示します。

[モデルと応答の仕様](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference)に従い、利用できるモデルをアカウントから取得します。公開 Responses エンドポイントへ `store: false`、`stream: true` で送り、`response.completed` を受け取った応答だけを操作に使います。途中の断片、利用上限、未完了や通信切断では操作しません。GPT の API キー方式へ自動切り替えは行いません。
