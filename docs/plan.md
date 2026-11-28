# 計画

## 目標

ほかのリポジトリが少ない手間で、メール認証つきの静的サイトを Cloudflare Workers に出せるようにする。

主な利用者は作者本人で、作者が便利に使えることを優先する。友人に紹介できるのはおまけとする。このリポジトリは public なので、公開されて困る値は入れない。

完了条件はこのリポジトリの外に新しい private リポジトリを作り、そこからこのフレームワークでデプロイしたサイトが次のとおりに動くこと。

- デプロイする人は Cloudflare アカウントでログインして見られる
- 許可したメールは PIN でログインして見られる
- 許可していないメールには PIN が届かない
- preview URL から迂回できない

## 方式

Access は2段で使う。

- アカウント全体: すべての Worker に「Cloudflare アカウントのメンバーだけ」のポリシーをかける。アカウントごとに1回だけ設定する。
- Worker ごと: サイトごとに、Cloudflare アカウントのメンバーと許可メールを許可する Access アプリを作る。デプロイのたびに API で作成・更新する。

Worker ごとのアプリはアカウント全体のポリシーより優先される。Worker ごとのアプリが消えても、アカウント全体のポリシーに戻るだけで公開状態にはならない。

Terraform は使わない。管理するのは Worker ごとのアプリ1つだけで、API の作成・更新で足りるため。state を置く R2 バケットと鍵が要らなくなる。

## 試作で確かめたこと（2026-11-28）

- アカウント全体のポリシーを先に作ってから新しい Worker をデプロイすると、最初のレスポンスから Access のログイン画面へのリダイレクトになる。デプロイ中に約68回/秒で5,087回アクセスし、200 は0回だった。約15ミリ秒より短い隙間は測れていないが、そこまでは気にしないことにした。
- Worker ごとのアプリは `POST /accounts/{account_id}/access/apps` に `destinations: [{"type": "worker", "worker_id": ...}]` を渡して作れる。`allowed_idps` に Cloudflare アカウントとメールの PIN の両方を、`include` に `cloudflare_account_member` と `email` の両方を指定できる。ダッシュボードではこの組み合わせを選べない。
- 許可していないメールには PIN が届かない。アカウントのメンバーでも、メールの PIN では入れない。

## サイトリポジトリが持つもの

| 種類 | 名前 | 内容 |
|---|---|---|
| Secret | `CLOUDFLARE_API_TOKEN` | アカウントの API トークン |
| Variable | `CLOUDFLARE_ACCOUNT_ID` | アカウント ID |
| Variable | `ALLOWED_EMAILS` | 許可するメール（改行区切り、任意） |

action の入力は上の3つと、`assets_dir`（デフォルト `public`）、`worker_name`（デフォルトはリポジトリ名）。

API トークンには次の権限を付ける。

- Workers Scripts: Edit
- Access: Apps and Policies: Edit
- Access: Organizations, Identity Providers, and Groups: Read（ログイン方法の ID を引くため）

## PR

| PR | 内容 | 依存 |
|---|---|---|
| A | CLAUDE.md とこの計画 | なし |
| B | デプロイの composite action と README | A |
| C | 外部リポジトリでの通しの確認と `v1` タグ | B |

アカウントの初回準備はスクリプトにせず、README に手順を書く。作者のアカウントは準備が済んでおり、友人への紹介はおまけなので、スクリプトの手間に見合わない。

### PR A: CLAUDE.md とこの計画

- [ ] CLAUDE.md に変わらない決まりを書く（デフォルトで非公開、public なリポジトリからはデプロイしない、個人のメールアドレスとアカウント ID をコミットしない）
- [ ] この計画を `docs/plan.md` に置く
- [ ] 確認: 公開してはいけない値が入っていないことを、差分の検索で確かめる

### PR B: デプロイの composite action と README

- 編集するファイル: `action.yml`、`README.md`（アカウントの初回準備の手順を含む）、`.github/workflows/ci.yml`
- [ ] 作るもの: 次の順に動く action
  1. 実行元が private リポジトリであることと、入力の形式を確かめる
  2. アカウント全体のアプリがあることを確かめる。なければデプロイせずに止め、README の初回準備の手順を案内する
  3. wrangler の設定を生成してデプロイする（`workers_dev: true`、`preview_urls: false`。利用者の wrangler 設定は使わない）
  4. Worker ID を引き、Worker ごとのアプリを作成または更新する
  5. 同じ Worker 名のアプリが別のリポジトリのものなら、更新せずに止める（アプリ名にリポジトリ名を入れて見分ける）
- [ ] 見える結果: action の出力にサイトの URL が出る
- [ ] 確認: CI で actionlint と shellcheck が通る
- [ ] 確認（実環境）: PR C の通しの確認で行う

### PR C: 外部リポジトリでの通しの確認と `v1` タグ

- [ ] テスト用の private リポジトリを作り、PR B のブランチを参照してデプロイする
- [ ] 確認（実環境）: 完了条件の4項目を、ブラウザのプライベートウィンドウで確かめる
- [ ] 確認（実環境）: `ALLOWED_EMAILS` を変えて再実行すると、追加したメールに PIN が届き、外したメールには届かなくなる
- [ ] 確認（実環境）: 同じ Worker 名を別のリポジトリからデプロイすると失敗する
- [ ] B を merge したあと `v1` タグを打ち、テスト用リポジトリの参照を `@v1` に変えて同じ確認をもう一度行う
- [ ] テスト用リポジトリ、その Worker、Worker ごとのアプリを削除する

## 後回しにすること

- サイトを片付ける手段。Worker を消すと、Worker ごとのアプリが残る。残っても誰にも何も見えないが、一覧に溜まる。
- Claude Code の plugin（サイトのセットアップと許可メールの管理の skill）。README の手順で足りるか、PR C のあとで判断する。
- `cf` CLI への切り替え。stable になってから、action の中だけを差し替える。
