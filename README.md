# cloudflare-workers-site-deploy

private な GitHub リポジトリにある静的ファイルを、Cloudflare Access で守った Cloudflare Worker としてデプロイする GitHub Action です。

デプロイしたサイトは次の人だけが見られます。

- Cloudflare アカウントのメンバー。Cloudflare アカウントでログインします。
- `ALLOWED_EMAILS` に書いたメールアドレスの人。メールに届く PIN でログインします。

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
4. wrangler の設定を生成してデプロイします。サイトリポジトリの wrangler 設定は使わず、preview URL は無効にします。
5. Worker ごとのアプリを作成または更新し、書き込んだあとに読み直して設定どおりになったことを確かめます。アプリがすでに設定どおりなら、何も書き込みません。

## アカウントの初回準備

Cloudflare アカウントごとに1回だけ行います。

### 1. workers.dev のサブドメインを用意する

Cloudflare ダッシュボードで「Workers & Pages」を開き、workers.dev のサブドメインがあることを確かめ、無ければ作ります。サイトの URL は `https://<Worker 名>.<サブドメイン>.workers.dev` になります。

### 2. すべての Worker を Access で守る

1. 「Workers & Pages」の「Protect all Workers」で「Enable Access」を選びます。
2. 「All traffic」を選びます。「Previews only」では本番の URL が守られないので、action はデプロイせずに止まります。
3. 「Authentication policy」で「Cloudflare account」を選びます。
4. 「Enable Access」を選び、続けて「Apply Access」を選びます。

### 3. ログイン方法を2つ用意する

「Zero Trust」>「Integrations」>「Identity providers」に次の2つがあることを確かめます。無いものは「Add new identity provider」で追加します。

- Cloudflare。追加するときは「Restrict to account members」を有効にします。
- One-time PIN

### 4. API トークンを作る

「My Profile」>「API Tokens」>「Create Token」から Custom token を作り、次の権限を付けます。

| 種類 | 権限 |
|---|---|
| Account | Workers Scripts: Edit |
| Account | Access: Apps and Policies: Edit |
| Account | Access: Organizations, Identity Providers, and Groups: Read |

「Account Resources」ではデプロイ先のアカウントだけを選びます。

このトークンがあれば、アカウントのすべての Worker と Access の設定を変えられます。サイトリポジトリに書き込める人は workflow を通してトークンを使えるので、書き込み権限は信頼できる人にだけ渡してください。サイトを見せたいだけの人は `ALLOWED_EMAILS` に追加します。

## サイトリポジトリでの使い方

### 1. secret と variable を登録する

サイトリポジトリの「Settings」>「Secrets and variables」>「Actions」で、次の値を登録します。

| 種類 | 名前 | 値 |
|---|---|---|
| Secret | `CLOUDFLARE_API_TOKEN` | 初回準備の 4 で作ったトークン |
| Variable | `CLOUDFLARE_ACCOUNT_ID` | Cloudflare のアカウント ID。ダッシュボードの URL `https://dash.cloudflare.com/<アカウント ID>/` に含まれる 32 文字 |
| Variable | `ALLOWED_EMAILS` | 任意。PIN で見られるようにするメールアドレス。1行に1つ書く |

### 2. workflow を置く

`.github/workflows/deploy.yml` を作ります。

```yaml
name: Deploy

on:
  push:
    branches:
      - main
  workflow_dispatch: {}

# 2つの実行が同時に Worker ごとのアプリを作ると、アプリが2つできてしまうので、1つずつ動かす。
concurrency:
  group: deploy
  cancel-in-progress: false

permissions:
  contents: read

jobs:
  deploy:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v7
        with:
          persist-credentials: false

      - uses: pencilrocketman/cloudflare-workers-site-deploy@v1
        with:
          cloudflare_api_token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          cloudflare_account_id: ${{ vars.CLOUDFLARE_ACCOUNT_ID }}
          allowed_emails: ${{ vars.ALLOWED_EMAILS }}
```

ビルドが要るサイトでは、`actions/checkout` とこの action のあいだでビルドし、出力先のディレクトリを `assets_dir` に指定します。

### 3. デプロイする

`main` に push するとデプロイされます。サイトの URL は workflow の実行結果の画面と、この action の出力 `url` に出ます。

`ALLOWED_EMAILS` を変えたときは、workflow をもう一度実行すると Access に反映されます。「Actions」タブから実行するか、`gh workflow run deploy.yml` を実行します。

### inputs

| 名前 | 必須 | デフォルト | 説明 |
|---|---|---|---|
| `cloudflare_api_token` | ○ | | Cloudflare の API トークン |
| `cloudflare_account_id` | ○ | | Cloudflare のアカウント ID |
| `allowed_emails` | | 空 | PIN で見られるようにするメールアドレス。改行かカンマで区切る。アカウントのメンバーはいつでも見られる |
| `assets_dir` | | `public` | デプロイするディレクトリ。workspace からの相対パスで書く |
| `worker_name` | | リポジトリ名 | Worker 名。小文字にし、英数字とハイフン以外の文字はハイフンに置き換える |

### outputs

| 名前 | 説明 |
|---|---|
| `worker_name` | デプロイした Worker の名前 |
| `url` | サイトの URL |

## 注意

- Worker ごとのアプリの名前は `<Worker 名> (<owner>/<repo>)` です。action は括弧の中のリポジトリ名でアプリの持ち主を見分け、別のリポジトリのアプリが守っている Worker にはデプロイしません。
- `worker_name` を指定したままリポジトリの名前を変えると、アプリ名の括弧の中が古い名前のままなので、デプロイが止まります。「Zero Trust」>「Access」>「Applications」でアプリ名を新しいリポジトリ名に直すか、アプリを削除してから実行します。`worker_name` を指定していなければ、新しい名前の Worker が別に作られ、古い Worker とアプリは残ります。
- Worker ごとのアプリは action が管理します。ダッシュボードで変えても、次のデプロイで元に戻ります。
- Worker ごとのアプリが同じ Worker に2つ以上あると、デプロイが止まります。1つを残して削除してください。
- `assets_dir: .` にするとリポジトリ全体がデプロイされます。`.github` などを除くには、そのディレクトリに `.assetsignore` を置きます。
- サイトを片付ける手段はまだありません。Worker と Worker ごとのアプリを手作業で削除します。

## バージョン

`@v1` のようにメジャーバージョンのタグで参照します。互換性のない変更はメジャーバージョンを上げて出します。
