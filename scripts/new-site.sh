#!/usr/bin/env bash
# サイトリポジトリを private で作り、デプロイに要る secret と variable を登録して、デプロイの結果を待つ。
# 何度実行しても同じ状態になるように、いまの状態を読んでから足りないものだけを作る。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
# GitHub の URL から bash <(curl ...) で実行すると、隣に templates が無いので、あとで main から取ってくる。
templates=$root/templates
[ -f "$templates/deploy.yml" ] || templates=
setup_url="https://github.com/pencilrocketman/cloudflare-workers-site-deploy#アカウントの初回準備"
keychain_service=cloudflare-workers-site-deploy

fail() {
  echo "error: $*" >&2
  exit 1
}

[ $# -ge 1 ] || fail "usage: scripts/new-site.sh [<owner>/]<name> [email ...]"
case $1 in
  */*) owner=${1%%/*} name=${1#*/} ;;
  *) owner='' name=$1 ;;
esac
shift

# 名前はローカルのディレクトリ名にもなるので、GitHub が使える文字に絞り、. と - で始まる名前も断る。
[[ $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] \
  || fail "Repository name '$name' must be letters, digits, '_', '.', and '-', and must not start with '.' or '-'."
[ -z "$owner" ] || [[ $owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] \
  || fail "Owner '$owner' must be letters, digits, and '-'."
for email; do
  [[ $email =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || fail "Invalid email address: $email"
done

token=${CLOUDFLARE_API_TOKEN:-}
[ -n "$token" ] || token=$(security find-generic-password -s "$keychain_service" -w 2>/dev/null) || true
if [ -z "$token" ]; then
  cat >&2 <<EOF
error: No Cloudflare API token. Copy the token, and save it in the keychain once:

  security add-generic-password -U -a "\$USER" -s $keychain_service -w "\$(pbpaste)"

Or set CLOUDFLARE_API_TOKEN. To create the token, follow the one-time account setup:
$setup_url
EOF
  exit 1
fi

# トークンをコマンドラインに載せないように、ヘッダーは標準入力から curl に渡す。
cf_get() {
  local response
  response=$(printf 'Authorization: Bearer %s\n' "$token" | curl -sS -H @- "https://api.cloudflare.com/client/v4$1") \
    || fail "Could not reach the Cloudflare API (GET $1)."
  jq -e '.success == true' <<<"$response" >/dev/null 2>&1 \
    || fail "Cloudflare API error (GET $1): $(jq -r '[.errors[]? | "\(.code) \(.message)"] | join("; ")' <<<"$response" 2>/dev/null || echo "${response:0:500}")"
  printf '%s\n' "$response"
}

account_id=${CLOUDFLARE_ACCOUNT_ID:-}
if [ -z "$account_id" ]; then
  accounts=$(cf_get /accounts)
  count=$(jq '.result_info.total_count // (.result | length)' <<<"$accounts")
  [ "$count" = 1 ] || fail "The token can access $count Cloudflare accounts, not 1. Set CLOUDFLARE_ACCOUNT_ID to the account to deploy to."
  account_id=$(jq -r '.result[0].id' <<<"$accounts")
fi
[[ $account_id =~ ^[0-9a-f]{32}$ ]] || fail "CLOUDFLARE_ACCOUNT_ID must be 32 lowercase hexadecimal characters."

# action と同じ前提を、GitHub に書き込む前に確かめる。止めるのは action の役目で、ここは早く気づかせるためにある。
apps=$(cf_get "/accounts/$account_id/access/apps")
jq -e 'any(.result[]; any(.destinations[]?; .type == "all_workers"))' <<<"$apps" >/dev/null \
  || fail "No Access application protects all Workers in this account. Do the one-time account setup first: $setup_url"
idps=$(cf_get "/accounts/$account_id/access/identity_providers")
jq -e 'any(.result[]; .type == "cloudflare") and any(.result[]; .type == "onetimepin")' <<<"$idps" >/dev/null \
  || fail "Access needs both the Cloudflare and the One-time PIN login methods. Do the one-time account setup first: $setup_url"
subdomain=$(cf_get "/accounts/$account_id/workers/subdomain")
jq -e '.result.subdomain | length > 0' <<<"$subdomain" >/dev/null \
  || fail "This account has no workers.dev subdomain. Do the one-time account setup first: $setup_url"

[ -n "$owner" ] || owner=$(gh api user --jq .login)
repo=$owner/$name

# リポジトリが無いと gh は失敗するので、終了コードではなく応答の NOT_FOUND で見分ける。
# shellcheck disable=SC2016 # $owner と $name は GraphQL の変数で、シェルには展開させない
state=$(gh api graphql -f owner="$owner" -f name="$name" \
  -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { isPrivate isEmpty } }' 2>/dev/null \
  | jq -r '.data.repository as $r
    | if $r == null then (if any(.errors[]?; .type == "NOT_FOUND") then "missing" else "unknown" end)
      elif ($r.isPrivate | not) then "public"
      elif $r.isEmpty then "empty"
      else "filled"
      end') || true
case $state in
  missing | empty | filled) ;;
  public) fail "$repo is public. Sites deploy only from private repositories. Make it private, or choose another name." ;;
  *) fail "Could not look up $repo on GitHub. Check that gh is logged in with 'gh auth status'." ;;
esac
# メールアドレスはサイトリポジトリのファイルで持つので、作ったあとはファイルを直してもらう。
[ "$state" != filled ] || [ $# -eq 0 ] \
  || fail "$repo already has files. To change who can view the site, edit allowed-emails.txt in it and push to main."

# 空のリポジトリには、前の実行が push の前に止まったときも含めて、ファイルを置いて push する。
if [ "$state" != filled ]; then
  case "$(pwd -P)/" in
    "$root"/*) [ -z "$templates" ] || fail "This clones $repo into ./$name, which is inside this repository. Run it from the directory where you keep repositories." ;;
  esac
  if [ -e "$name" ]; then
    origin=
    [ ! -e "$name/.git" ] || origin=$(git -C "$name" config --get remote.origin.url || true)
    want=$(printf '%s' "$repo" | tr '[:upper:]' '[:lower:]')
    case $(printf '%s' "$origin" | tr '[:upper:]' '[:lower:]') in
      *github.com[:/]"$want" | *github.com[:/]"$want".git) ;;
      *) fail "./$name exists and is not a clone of $repo. Move it, or run this from another directory." ;;
    esac
  fi
fi

# GitHub に書き込む前に取ってきて、取れなければ何も作らずに止める。
if [ "$state" != filled ] && [ -z "$templates" ]; then
  templates=$(mktemp -d)
  trap 'rm -rf "$templates"' EXIT
  for file in deploy.yml index.html; do
    curl -fsSL "https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/templates/$file" -o "$templates/$file" \
      || fail "Could not download templates/$file from GitHub."
  done
fi

if [ "$state" = missing ]; then
  gh repo create "$repo" --private
fi

# push で始まる run が secret を読めるように、push より先に登録する。
printf '%s' "$token" | gh secret set CLOUDFLARE_API_TOKEN --repo "$repo"
gh variable set CLOUDFLARE_ACCOUNT_ID --repo "$repo" --body "$account_id"

# 置いてあるファイルは上書きしない。
add_file() {
  [ ! -e "$name/$2" ] || return 0
  mkdir -p "$(dirname "$name/$2")"
  cp "$templates/$1" "$name/$2"
}

latest_run() {
  gh run list --repo "$repo" "$@" --limit 1 --json databaseId --jq '.[0].databaseId // empty'
}

# run は少し遅れて現れるので、$1 と違う run が絞り込み ($2 以降) に現れるまで待つ。
wait_for_run() {
  local before=$1 id
  shift
  for _ in $(seq 60); do
    id=$(latest_run "$@")
    if [ -n "$id" ] && [ "$id" != "$before" ]; then
      echo "$id"
      return
    fi
    sleep 2
  done
  fail "No deploy run started within two minutes. See https://github.com/$repo/actions"
}

if [ "$state" != filled ]; then
  [ -e "$name" ] || gh repo clone "$repo" "$name"
  add_file deploy.yml .github/workflows/deploy.yml
  add_file index.html public/index.html
  if [ ! -e "$name/allowed-emails.txt" ]; then
    {
      echo "# Email addresses that can view the site with a one-time PIN, one per line."
      echo "# Members of the Cloudflare account can always view the site."
      [ $# -eq 0 ] || printf '%s\n' "$@"
    } >"$name/allowed-emails.txt"
  fi
  git -C "$name" add .github/workflows/deploy.yml public/index.html allowed-emails.txt
  git -C "$name" diff --cached --quiet || git -C "$name" commit -q -m "Add the deploy workflow, the allowed emails, and a placeholder page"
  # workflow は main への push で動くので、clone したときのブランチ名によらず main に push する。
  git -C "$name" branch -M main
  git -C "$name" push -u origin main
  run_id=$(wait_for_run "" --commit "$(git -C "$name" rev-parse HEAD)")
else
  before=$(latest_run --workflow deploy.yml --event workflow_dispatch)
  gh workflow run deploy.yml --repo "$repo" >/dev/null
  run_id=$(wait_for_run "$before" --workflow deploy.yml --event workflow_dispatch)
fi

run_url=https://github.com/$repo/actions/runs/$run_id
echo "Waiting for the deploy run: $run_url"
gh run watch "$run_id" --repo "$repo" --exit-status --compact || fail "The deploy run did not succeed: $run_url"

# action はサイトの URL を notice の注釈に出す。デプロイは済んでいるので、引けなくても失敗にしない。
site_url=$(gh api "repos/$repo/actions/runs/$run_id/jobs" --jq '.jobs[].id' | while read -r job; do
  gh api "repos/$repo/check-runs/$job/annotations" --jq '.[] | select(.title == "Deployed") | .message'
done) || true
echo "Site: ${site_url:-not found in the notices of the run}"
echo "Run: $run_url (success)"
