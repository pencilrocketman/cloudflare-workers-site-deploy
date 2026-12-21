# cloudflare-workers-site-deploy

[English](README.md) | 日本語 | [简体中文](README.zh-CN.md)

private な GitHub リポジトリにある静的ファイルを、Cloudflare Access で守った Cloudflare Worker としてデプロイする GitHub Action です。Worker のスクリプトも一緒にデプロイでき、スクリプトに D1 データベースをつなぐこともできます。

デプロイしたサイトは次の人だけが見られます。

- Cloudflare アカウントのメンバー。Cloudflare アカウントでログインします。
- サイトリポジトリの `allowed-emails.txt` に書いたメールアドレスの人。メールに届く PIN でログインします。

ログイン画面でほかのメールアドレスを入れても、PIN は届きません。誰でも見られるサイトにするオプションはありません。

## 仕組み

Access のアプリを2段で使います。

- アカウント全体のアプリは、すべての Worker を見られる人を Cloudflare アカウントのメンバーに限ります。アカウントごとに1回、手作業で作ります。
- Worker ごとのアプリは、その Worker を見られる人をアカウントのメンバーと許可したメールアドレスの人にします。action がデプロイのたびに作成または更新します。

Worker ごとのアプリはアカウント全体のアプリより優先されます。Worker ごとのアプリがまだ無いときや消えたときは、アカウント全体のアプリが Worker を守るので、サイトが誰にでも見える状態にはなりません。

action は次の順に動きます。

1. 実行元が private リポジトリであることと、入力の形式を確かめます。
2. アカウント全体のアプリと、2つのログイン方法（Cloudflare と One-time PIN）があることを確かめます。無ければデプロイせずに止まります。
3. 同じ名前の Worker が別のリポジトリのものなら、デプロイせずに止まります。
4. `d1_database` を指定したときは、D1 データベースを名前で探し、無ければ作ります。`migrations` ディレクトリがあれば、その中のマイグレーションを適用します。
5. wrangler の設定を生成してデプロイします。サイトリポジトリの wrangler 設定は使わず、preview URL は無効にします。
6. Worker ごとのアプリを作成または更新し、書き込んだあとに読み直して設定どおりになったことを確かめます。アプリがすでに設定どおりなら、何も書き込みません。

## アカウントの初回準備

Cloudflare アカウントごとに1回だけ、アカウントを次の状態にしておきます。ダッシュボードでの操作方法はここには書きません。Cloudflare のドキュメントを見てください。

`scripts/new-site.sh` は、デプロイの前に 2 から 4 があるかを、5 のトークンを使って API で確かめます。足りないものがあれば、GitHub に何も書き込まずに止まります。許可する人の設定のような、それぞれの中身までは確かめません。

### 1. Zero Trust を使えるようにする

Access は Zero Trust の機能なので、アカウントで Zero Trust を使えるようにしておきます。Free プランで足ります（50 ユーザーまで）。Free プランでも、申し込むときに支払い方法の登録が要ります。

### 2. workers.dev のサブドメインがある

サイトの URL は `https://<Worker 名>.<サブドメイン>.workers.dev` になります。

### 3. すべての Worker を Access で守る

アカウントのすべての Worker を対象にした Access アプリを1つ用意し、Cloudflare アカウントのメンバーだけを許可します。対象には本番の URL を含めます。プレビューの URL だけを対象にしたアプリでは、action はデプロイせずに止まります。

このアプリがあると、新しい Worker も作られた直後から守られます。action は Worker ごとのアプリを作り、許可するメールアドレスをそこに足します。

### 4. ログイン方法を2つ用意する

Access のログイン方法（identity provider）に、次の2つを追加します。

- Cloudflare。アカウントのメンバーだけがログインできる設定にします。
- One-time PIN。メールに届く PIN でログインします。

### 5. API トークンを作る

Custom token を作り、次の権限を付けます。

| 種類 | 権限 |
|---|---|
| Account | Workers Scripts: Edit |
| Account | Access: Apps and Policies: Edit |
| Account | Access: Organizations, Identity Providers, and Groups: Read |
| Account | D1: Edit |

D1: Edit は `d1_database` を指定するサイトがあるときだけ付けます。トークンを使えるアカウントはデプロイ先のアカウントだけにします。

トークンはアカウントごとに1つ作れば足ります。すべてのサイトリポジトリに同じトークンを登録します。

このトークンがあれば、アカウントのすべての Worker と Access の設定を変えられます。D1: Edit を付けたときは、すべての D1 データベースも変えられます。サイトリポジトリに書き込める人は workflow を通してトークンを使えるので、書き込み権限は信頼できる人にだけ渡してください。サイトを見せたいだけの人は `allowed-emails.txt` に追加します。

### 6. トークンをキーチェーンに保存する（macOS）

`scripts/new-site.sh` はキーチェーンからトークンを読みます。トークンをコピーしてから、次のコマンドを実行します。

```sh
security add-generic-password -U -a "$USER" -s cloudflare-workers-site-deploy -w "$(pbpaste)"
```

トークンを作り直したときも、同じコマンドで保存し直します。そのあとサイトリポジトリごとに `scripts/new-site.sh` を実行すると、secret が新しいトークンに変わります。

## サイトリポジトリでの使い方

`scripts/new-site.sh` を1回実行すると、サイトリポジトリの作成からデプロイまでが済みます。macOS で使うことを想定しています。

`gh`、`git`、`jq` を使います。先に `gh auth login` で GitHub にログインしておきます。

このリポジトリを clone する必要はありません。サイトリポジトリを置くディレクトリに移り、GitHub にあるスクリプトをそのまま実行します。サイトリポジトリの名前を渡します。

```sh
cd ~/src
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/new-site.sh) my-site
```

実行するたびに、このリポジトリの `main` にあるスクリプトと `templates` のファイルを使います。

スクリプトは次の順に動きます。

1. アカウントの初回準備が済んでいることを確かめます。済んでいなければ、GitHub に何も書き込まずに止まります。
2. private リポジトリ `<owner>/my-site` が無ければ作ります。owner は gh でログインしている GitHub のユーザーです。同じ名前の public リポジトリがあれば止まります。
3. secret `CLOUDFLARE_API_TOKEN` と variable `CLOUDFLARE_ACCOUNT_ID` を登録します。
4. サイトリポジトリが空なら、`./my-site` に clone し、[`templates/deploy.yml`](templates/deploy.yml)、空の `allowed-emails.txt`、仮のページ `public/index.html` を置いて `main` に push します。`./my-site` がすでにあり、そのサイトリポジトリの clone でなければ止まります。サイトリポジトリにファイルがあれば、ファイルには触らずに workflow を実行します。
5. デプロイが終わるまで待ち、サイトの URL を表示します。デプロイが失敗したときは、workflow の実行結果の URL を表示して止まります。

途中で止まったときは、同じコマンドをもう一度実行します。すでにあるものは作り直さず、足りないものだけを作ります。

作ったばかりのサイトは、Cloudflare アカウントのメンバーだけが見られます。ほかの人にも見せるには、[見られる人を変える](#見られる人を変える)のとおりに `allowed-emails.txt` にメールアドレスを書いて push します。

ほかに次の指定ができます。

- Organization にサイトリポジトリを作るときは、`my-org/my-site` のように owner を付けます。
- キーチェーンを使わないときは、環境変数 `CLOUDFLARE_API_TOKEN` にトークンを入れます。
- トークンが複数のアカウントを使えるときは、環境変数 `CLOUDFLARE_ACCOUNT_ID` にデプロイ先のアカウント ID を入れます。

サイトを更新するときは、サイトリポジトリの `main` に push します。ビルドが要るサイトでは、`.github/workflows/deploy.yml` の `actions/checkout` とこの action のあいだでビルドし、出力先のディレクトリを `assets_dir` に指定します。

### 見られる人を変える

サイトリポジトリの直下にある `allowed-emails.txt` に、PIN で見られるようにするメールアドレスを1行に1つ書きます。`#` で始まる行と空の行は読み飛ばします。

```text
# 家族
alice@example.com
bob@example.com
```

ファイルを直して `main` に push すると、そのデプロイで Access に反映されます。ファイルから消したメールアドレスの人は、ログインできなくなります。すでにログインしている人は、セッションが切れるまで（最長24時間）見られることがあります。

`allowed-emails.txt` が `assets_dir` の中にあると、サイトの一部として配信されてしまうので、action はデプロイせずに止まります。`assets_dir: .` のときは、デプロイするファイルを別のディレクトリに移します。

### Worker のスクリプトと D1 データベースを使う

静的ファイルだけでは足りないサイトでは、`main` に Worker のスクリプト（`src/index.ts` など）を指定します。パスが `assets_dir` のファイルに一致するリクエストには、スクリプトを動かさずにそのファイルが返ります。それ以外のリクエストではスクリプトが動き、`env.ASSETS` から静的ファイルを返すこともできます。

データを保存するときは、`d1_database` にデータベースの名前も指定します。スクリプトからは `env.DB` でデータベースを使えます。データベースが無ければ action が作ります。サイトリポジトリの直下の `migrations` ディレクトリに SQL のマイグレーションを置くと、action はデプロイするたびに、まだ適用していないマイグレーションを先に `wrangler d1 migrations apply` で適用します。マイグレーションが失敗したときは、デプロイせずに止まります。

```yaml
      - uses: pencilrocketman/cloudflare-workers-site-deploy@v1
        with:
          cloudflare_api_token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          cloudflare_account_id: ${{ vars.CLOUDFLARE_ACCOUNT_ID }}
          main: src/index.ts
          d1_database: my-site
```

`main` や `migrations` が `assets_dir` の中にあると、サイトの一部として配信されてしまうので、action はデプロイせずに止まります。

### inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `cloudflare_api_token` | ○ | | Cloudflare の API トークン |
| `cloudflare_account_id` | ○ | | Cloudflare のアカウント ID |
| `assets_dir` | | `public` | デプロイするディレクトリ。workspace からの相対パスで書く |
| `worker_name` | | リポジトリ名 | Worker 名。小文字にし、英数字とハイフン以外の文字はハイフンに置き換える |
| `main` | | なし | Worker のスクリプト。workspace からの相対パスで書く。`assets_dir` の外に置く |
| `d1_database` | | なし | `env.DB` としてつなぐ D1 データベースの名前。英小文字、数字、`_`、`-` で書く。`main` も指定する |

### outputs

| 名前 | 説明 |
|---|---|
| `worker_name` | デプロイした Worker の名前 |
| `url` | サイトの URL |

## サイトを削除する

`scripts/delete-site.sh` に Worker の名前を渡して実行すると、その Worker と Worker ごとのアプリを Cloudflare から削除します。`worker_name` を指定していなければ、Worker の名前はサイトリポジトリの名前です。

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/delete-site.sh) my-site
```

削除するものを表示したあとで、Worker の名前の入力を求めます。同じ名前を入力したときだけ削除します。確認を省くときは `--yes` を付けます。トークンとアカウント ID は `scripts/new-site.sh` と同じところから読みます。

サイトリポジトリには触りません。サイトリポジトリが残っていると、次の push でサイトがまたデプロイされます。デプロイを止めるには、スクリプトが表示する `gh workflow disable deploy.yml --repo <owner>/my-site` を実行するか、サイトリポジトリを削除します。

Worker をダッシュボードで先に削除していても、スクリプトはアプリの名前からアプリを見つけて削除します。何も残っていなければ何もしません。

`scripts/delete-site.sh` は D1 データベースを削除しないので、データは残ります。要らなくなったら、Cloudflare のダッシュボードで削除してください。

## 注意

- Worker ごとのアプリの名前は `<Worker 名> (<owner>/<repo>)` です。action は括弧の中のリポジトリ名でアプリの持ち主を見分け、別のリポジトリのアプリが守っている Worker にはデプロイしません。
- `worker_name` を指定したままリポジトリの名前を変えると、アプリ名の括弧の中が古い名前のままなので、デプロイが止まります。Cloudflare のダッシュボードで、アプリ名の括弧の中を新しいリポジトリ名に直すか、アプリを削除してから実行します。`worker_name` を指定していなければ、新しい名前の Worker が別に作られ、古い Worker とアプリは残ります。
- Worker ごとのアプリは action が管理します。ダッシュボードで変えても、次のデプロイで元に戻ります。
- Worker ごとのアプリが同じ Worker に2つ以上あると、デプロイが止まります。1つを残して削除してください。
- 同じ `d1_database` を指定したサイトどうしは、1つのデータベースを共有します。サイトごとに別の名前を付けてください。
- `assets_dir: .` にするとリポジトリ全体がデプロイされます。`.github` などを除くには、そのディレクトリに `.assetsignore` を置きます。

## バージョン

`@v1` のようにメジャーバージョンのタグで参照します。互換性のない変更はメジャーバージョンを上げて出します。
