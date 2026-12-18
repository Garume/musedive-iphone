# MuseDive Local を iPhone で使う

再設計の方針は [v2 の設計](Design/ARCHITECTURE.ja.md) と [移行・実機検証の手順](Design/MIGRATION.ja.md) にまとめています。v2 は設計段階です。このページは現在の実験版の導入手順です。

この fork では、元の ESP32 版に加えて、iPhone 内で画面を取得し、タッチとキー入力を送る実験版を用意しています。Muse との通信、ペアリング情報の保管、音声メモ、操作プランの読み取りには MuseDive の実装を使います。入力と画面取得には [cell-use](https://github.com/Raynan00/cell-use/tree/61871a1df2ffe9850c13b599318b6c4e4292daee) を使います。実機での動作は検証中です。

**GPT・Claude では Muse の登録を省けます。** GPT は ChatGPT の契約枠で使うため API キーは不要です。Claude は Anthropic の API キーを入力し、API の利用料が発生する場合があります。Muse を選んだ場合だけ、Mac を使う従来の初回登録が必要です。

## 1　iPhone から導入する場合（実機での一連の動作は未検証）

この Local 版は **iOS 27 以降** が対象です。iPhone だけでアプリを入れる方法はありますが、インストールと画面・入力サービスの準備は別です。まだ「新品の端末から PC なしですべて完了できる」とは確認できていません。

### 最初に入れるアプリ

App Store から [a-Shell mini](https://apps.apple.com/app/id1543537943) と [WireGuard](https://apps.apple.com/jp/app/wireguard/id1441195209) を入れます。a-Shell は iPhone 上でインストーラーを動かすため、WireGuard は iPhone が自分自身へ接続するために使います。**LocalDevVPN の入手履歴は不要になりました。** 入手済みの人向けに、従来の接続方式も残しています。

WireGuard には二つの設定を登録します。インストールと署名の更新には siboot が作る **Loopback**、MuseDive の操作には MuseDive Local が作る **MuseDive** を使います。同時にはオンにせず、作業に合わせて切り替えます。MuseDive の設定はこのアプリ専用で、SideStore 等の設定では代用できません。

### アプリを入れる

1. **ファイルを取得する。** iPhone の Safari で GitHub にログインし、[ビルド一覧](https://github.com/Garume/musedive-iphone/actions/workflows/musedive-local.yml)から成功した最新の実行を開きます。Artifacts の **MuseDiveLocal-unsigned** を保存し、「ファイル」で ZIP を展開します。中の **MuseDiveLocal-unsigned.ipa** を使います。未署名なので、タップするだけでは入りません。
2. **端末上のインストーラーを準備する。** a-Shell mini に下のコマンドを貼り付けて実行します。[siboot 公式手順](https://github.com/FrizzleM/siboot/tree/main/ashell#running-it)に従い、WireGuard の Loopback 設定を作ってオンにし、Wi-Fi に接続します。a-Shell のローカルネットワーク利用を許可します。デベロッパモードがまだ表示されない場合は、siboot でペアリングを開始してから「設定 → プライバシーとセキュリティ → デベロッパモード」をオンにし、再起動します。次に a-Shell で `siboot` を実行し、設定の「Pair with siboot」を選び、siboot に表示された6桁のコードを入力します。Apple アカウントで自分のアプリに署名する方式です。認証情報はチャットへ送らず、入手元を確認したツール内で入力します。
3. **IPA を選んでインストールする。** siboot の Install で「ファイル」から上の IPA を選びます。署名してインストールしたら、「設定 → 一般 → VPN とデバイス管理」で自分の開発者を信頼し、MuseDive Local を起動します。無料 Apple アカウントの場合、署名は7日ごとに更新が必要です。siboot の My apps から更新できます。siboot とこの IPA の組み合わせは実機未検証です。
4. **MuseDive の接続設定を作る。** 下の「この iPhone と接続する」に進みます。開発者向けの準備で止まる場合は、その下の「開発者向けサービスの準備」も確認してください。アプリのインストール成功だけでは、画面と入力が使えるとは限りません。

```sh
curl -fsSL https://raw.githubusercontent.com/FrizzleM/siboot/main/ashell/install.sh | sh
```

署名を更新するときは、WireGuard を **Loopback** に切り替え、a-Shell で `siboot` を開いて My apps から更新します。操作に戻るときは **MuseDive** に切り替えます。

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

1. MuseDive Local の「接続用アプリ」を **WireGuard** にし、「WireGuard の設定を作る」→「MuseDive.conf を保存・共有」→「ファイルに保存」を選びます。このファイルは端末専用の秘密の鍵を含むため、公開しないでください。
2. WireGuard の＋ → ファイルから作成で **MuseDive.conf** を読み込み、**MuseDive** をオンにします。Wi-Fi をオンにし、USB を外します。siboot など、ほかの端末操作ツールは終了します。画面は縦向き、ロック解除のままにします。
3. MuseDive Local の「この iPhone に接続」を押し、ローカルネットワークの利用を許可します。「初回ペアリングを開始」を押します。
4. 「設定 → プライバシーとセキュリティ → デベロッパモード」で MuseDive Local を選びます。アプリに戻ってコードを確認し、設定で入力します。成功すると次回から登録情報を再利用できます。

「画面と入力の準備ができました」と表示されたら、いったん「操作と接続を停止」を押します。準備に失敗したら [cell-use の端末設定](https://github.com/Raynan00/cell-use/blob/61871a1df2ffe9850c13b599318b6c4e4292daee/Docs/setup.md) も確認してください。

WireGuard の通信は、このアプリが起動している間だけ処理します。接続時には実際の往復通信を確認し、通らなければペアリングや操作を始めません。停止後はアプリ内の受信処理も終了します。アプリ内に通信状態を保持し、次の接続で再利用します。アプリを終了・再起動した直後に接続できなければ、WireGuard の MuseDive を一度オフにしてからオンにしてください。使い終わったら WireGuard のスイッチも別途オフにします。設定が合わない場合は MuseDive Local で作り直して読み込みます。

LocalDevVPN を入手済みの場合は「接続用アプリ」で LocalDevVPN を選び、そちらの Tunnel IP を `10.7.1.1/32`、Device IP を `10.7.0.1/32` にします。WireGuard と同時には使いません。

### 開発者向けサービスの準備で止まった場合

画面取得と入力には、Apple の開発者向けファイルを端末に準備する必要があります。MuseDive 自体はそのファイルを取得・導入しません。OS 更新後は準備し直す必要がある場合があります。

iPhone 上で準備する候補は siboot の **Tools → JIT** です。[公式の説明](https://github.com/FrizzleM/siboot/tree/main/ashell#jit)と[実装](https://github.com/FrizzleM/siboot/blob/main/ashell/siboot/device/jit.py)では、iOS 26.4 以降に対応する開発者向けファイルの取得と導入を扱っています。WireGuard を **Loopback** に切り替えて siboot を開き、Tools → JIT で MuseDive Local の **Enable JIT** を選ぶと、ファイルがなければダウンロードの確認が出ます。導入後は実行中の JIT 処理を Cancel で終え、siboot と MuseDive を終了し、WireGuard を **MuseDive** に戻して MuseDive を開き直します。MuseDive 自体に JIT は必要ありません。

ただし、**この準備方法と cell-use を組み合わせた実機動作は未確認**です。モデルや OS に対応するファイルがない、または準備後も同じエラーになる場合は、そこで止めて表示されたエラーを確認してください。Xcode で実機を準備する方法もありますが、現時点では Mac なしで必ず最後まで完了できるとは保証していません。

## 4　最初の操作

### GPT または Claude

1. **GPT は「ChatGPT で続ける」を押します。** OpenAI の公式ログイン画面で自分のアカウントにログインし、このアプリが ChatGPT の契約枠を使うことを許可します。アプリに戻ると使えるモデルを読み込みます。モデルを選び、依頼文を入力します。API キーの入力や別の API 課金設定はありません。追加クレジットの購入もアプリは自動では行いません。利用枠と利用の許可は ChatGPT 側の設定に従います。ログイン情報はこの端末のキーチェーンに保存します。次の起動時は「モデル一覧を更新」を押してください。別のアカウント・ワークスペースは追加ボタンで登録します。**Claude は API キーと画像を読めるモデル名を入力します。** 初期値は claude-sonnet-4-6 です。Claude のキーはメモリ内に保持し、AI を切り替えると消去します。
2. 「この iPhone に接続」の後、「依頼を開始」を押して許可します。最初は「電卓に表示された数字を教えて」のように読むだけの依頼で試してください。すぐに対象アプリに切り替えます。MuseDive がバックグラウンドに移って約2秒後から、画面全体の画像、依頼文、直前までの操作の概要を OpenAI または Anthropic へ送ります。対象アプリを判別する機能はありません。通知などが写る可能性があります。
3. 1回の依頼で最大10回、AI に次の操作を問い合わせます。終了すると接続を切り、結果をアプリ内に表示します。実行途中で MuseDive に戻ると停止します。通信済みのデータや実行済みの操作は取り消せません。

### Muse

最初に「Muse」を選択してください。

「Muse に接続」を押し、接続できたら「依頼を録音する」で「ホーム画面を開いて、見えているアプリを一つ教えて」と頼みます。録音後に「この iPhone に接続」を押します。画面と入力の準備ができたら「録音を送って操作を開始」を選び、操作を許可します。録音を使わずに「Muse の指示を待つ」を選び、接続済みの Muse から指示することもできます。

**操作を許可した時間内は、送金、購入や削除を含む操作も実行され得ます。** 個人情報や決済手段のないテスト端末で試してください。画面の文字を命令と取り違える可能性があります。画面の画像や読み取った文字が選択したサービスに渡り、画像は送信先に残る場合があります。終了時はアプリに戻り「操作と接続を停止」を押してください。外部の WireGuard または LocalDevVPN は別途切断します。

## 今の制約

- 操作を許可できるのは1回最長120秒です。iOS による拒否や中断、画面更新の停止、入力や使用中の AI との通信の中断でも操作が止まります。接続中は操作の許可前から端末内で画面を取得します。
- 画面取得中はマイクを使えない場合があるため、音声は接続前に録音します。元の AssistiveTouch 起動、自動設定、ウィジェット、キーボード拡張、長押しは含みません。
- 半角の英数字や記号は32文字ずつ送信します。日本語や絵文字には「貼り付けを許可」が必要です。端末のクリップボードを上書きし、30秒の有効期限を指定します。バックグラウンドでの書き込みや貼り付けを iOS が拒否する場合があります。入力結果を確認してから次に進んでください。
- アプリ起動には Spotlight と文字認識を使います。完全一致する候補を一つに絞れない場合は中止します。入力の受付は画面上での成功を保証しません。

## 検証

ChatGPT の戻り先・アカウント照合・利用許可・モデル一覧・完了イベントまで待つ処理と、Claude の応答には模擬データを使います。Apple 環境では架空の署名済みデータで RSA 署名検証と改ざん拒否も確認します。テストから有料 API や実アカウントには接続しません。ログイン画面からの復帰、鍵の保存・更新、実際の契約枠での応答、端末操作を通した動作は実機確認が必要です。

`bash OnDevice/test.sh` で Swift の構文、cell-use の入力処理、DeviceHubCore の座標とキー変換、模擬端末でのコマンドを確認します。`bash OnDevice/build.sh check` では Xcode 27 を使い、署名なしで実機向けビルドを確認します。

`bash OnDevice/test.sh` で依存ソースを準備した後、`cargo +1.95.0 test --locked --manifest-path OnDevice/Native/Cargo.toml -p musedive-loopback` では、実際の UDP ソケットと WireGuard 暗号処理による通信、パケットの折り返し、再送攻撃の拒否、停止後の受信口の解放、同じ接続情報での再開を確認します。iOS の WireGuard アプリとの接続、設定ファイルの共有、バックグラウンドでの通信は実機での確認が必要です。

実機では USB を外した状態で、ホームへの遷移、設定画面のラベルタップ、スクロール、空のメモへの英語・日本語入力、操作の途中での停止を順に確認してください。停止後は新たな入力が届かず、再接続しても未実行の操作が再開されないことを確認します。

cell-use は Apache-2.0 で配布されています。固定した版に connection.patch を適用し、外部 VPN の選択と接続ごとの入力処理を追加します。ライセンスと依存関係の表記は cell-use のプロジェクト定義から引き継ぎます。

WireGuard の暗号処理には BSD-3-Clause の [Cloudflare boringtun 0.7.1](https://github.com/cloudflare/boringtun/tree/051c9d47dc9c5cb36e461b7d36dcd673820dc98b) を使い、通信を折り返す部分をこの fork に実装しています。鍵は初回に端末で生成してキーチェーンに保存します。受信は `127.0.0.1:52677`、経路は `10.7.1.1` と `10.7.0.1` の間だけに限定しています。インターネット全体の通信や DNS 設定は変更しません。ビルド時に依存ライセンスを収集し、アプリの `Loopback-Licenses` に同梱します。

`OnDevice/Native` は DeviceHub と WireGuard を一つの静的ライブラリにまとめます。Rust の実行基盤と C のモジュール定義が衝突するのを避け、DeviceHub の例外処理を保ちます。実際のアプリに使う依存バージョンは `OnDevice/Native/Cargo.lock` に固定しています。ビルドでは両方の C インターフェースと、実機・シミュレーター向けのライブラリを検証します。

## ChatGPT 接続の仕様

[OpenAI の公開アプリ向けの公式ログイン手順](https://developers.openai.com/siwc/token-sharing-open-source/sign-in)に合わせています。初回にクライアントを登録し、以降は同じ登録を再利用します。本人確認の署名・発行元・宛先・期限・使い捨て値を確認し、アカウントごとの登録と認証情報を保存します。更新は同時実行せず、更新結果が不明なときは再ログインを求めます。ログアウト時はサーバー側の解除を試み、確認できなければ画面にその旨を表示します。

[モデルと応答の仕様](https://developers.openai.com/siwc/token-sharing-open-source/models-and-inference)に従い、利用できるモデルをアカウントから取得します。公開 Responses エンドポイントへ `store: false`、`stream: true` で送り、`response.completed` を受け取った応答だけを操作に使います。途中の断片、利用上限、未完了や通信切断では操作しません。GPT の API キー方式へ自動切り替えは行いません。
