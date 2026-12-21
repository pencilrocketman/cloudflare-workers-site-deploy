# cloudflare-workers-site-deploy

private な GitHub リポジトリの静的ファイルを、Cloudflare Access で守った Worker としてデプロイする GitHub Action。Worker のスクリプトも一緒にデプロイでき、スクリプトに D1 データベースをつなぐこともできる。
計画と経緯は `docs/plan.md` にある。

## 変えない決まり

- サイトはデフォルトで非公開にする。誰でも見られるサイトにするオプションは作らない。
- 設定を間違えたときは、見られる人が減る側に倒す。Access の前提が満たされないときは、デプロイせずに止める。
- public なリポジトリからはデプロイしない。
- このリポジトリは public なので、個人のメールアドレス、アカウント ID、サイト名、トークンをコミットしない。
  例には `example.com` と `<account_id>` のような置き換え用の値を使う。
- Access の状態は Terraform では持たない。デプロイのたびに API で作成・更新し、何度実行しても同じ状態になるようにする。
