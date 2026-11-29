#!/usr/bin/env bash
# action.yml から呼ばれる。入力は環境変数で受け取る。
set -euo pipefail

setup_url="https://github.com/pencilrocketman/cloudflare-workers-site-deploy#アカウントの初回準備"

fail() {
  echo "::error::$*" >&2
  exit 1
}

# public なリポジトリではファイル自体が公開されているので、設定の間違いとみなして止める。
[ "${REPO_PRIVATE:-}" = true ] \
  || fail "This action deploys only from a private repository (github.event.repository.private is '${REPO_PRIVATE:-}')."

# アカウント ID と Worker 名は URL に埋め込むので、形式を絞る。
[[ $CLOUDFLARE_ACCOUNT_ID =~ ^[0-9a-f]{32}$ ]] \
  || fail "cloudflare_account_id must be 32 lowercase hexadecimal characters."

worker_name=$(printf '%s' "${INPUT_WORKER_NAME:-${GITHUB_REPOSITORY#*/}}" \
  | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//')
[[ $worker_name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || fail "worker_name '$worker_name' must be 1 to 63 characters of a-z, 0-9, and '-'."

assets_dir="$GITHUB_WORKSPACE/$INPUT_ASSETS_DIR"
[ -d "$assets_dir" ] \
  || fail "assets_dir '$INPUT_ASSETS_DIR' does not exist. Check out the repository and build the site before this action."

emails_file="$GITHUB_WORKSPACE/allowed-emails.txt"
file_emails=
if [ -f "$emails_file" ]; then
  # assets_dir の中にあると、サイトの一部として配信され、許可した人どうしでメールアドレスが見えてしまう。
  case "$(cd "$GITHUB_WORKSPACE" && pwd -P)/" in
    "$(cd "$assets_dir" && pwd -P)"/*)
      fail "allowed-emails.txt is inside assets_dir '$INPUT_ASSETS_DIR', so the site would serve it. Deploy another directory, or list the emails in the allowed_emails input instead." ;;
  esac
  file_emails=$(cat "$emails_file")
fi

emails=$(jq -cn --arg s "${INPUT_ALLOWED_EMAILS:-}"$'\n'"$file_emails" \
  '[$s | splits("\n") | select(test("^\\s*#") | not) | splits(",") | gsub("^\\s+|\\s+$"; "") | ascii_downcase | select(length > 0)] | unique')
invalid=$(jq -r 'map(select(test("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$") | not)) | join(", ")' <<<"$emails")
[ -z "$invalid" ] || fail "allowed_emails or allowed-emails.txt has invalid addresses: $invalid"

api_base="https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID"

# 応答を $response に入れ、success が true でなければ 1 を返す。
cf_request() {
  local method=$1 path=$2
  shift 2
  response=$(curl -sS -X "$method" \
    -H "Authorization: Bearer $CLOUDFLARE_API_TOKEN" \
    -H "Content-Type: application/json" \
    "$@" "$api_base$path") \
    || fail "Could not reach the Cloudflare API ($method $path)."
  jq -e '.success == true' <<<"$response" >/dev/null 2>&1
}

cf_error() {
  local errors
  errors=$(jq -r '[.errors[]? | "\(.code) \(.message)"] | join("; ")' <<<"$response" 2>/dev/null) \
    || errors=${response:0:500}
  fail "Cloudflare API error ($1): $errors"
}

cf_api() {
  cf_request "$@" || cf_error "$1 $2"
}

desired_app() {
  jq -cn \
    --arg name "$worker_name ($GITHUB_REPOSITORY)" \
    --arg policy "$worker_name - allowed" \
    --arg worker_id "$1" \
    --arg account_id "$CLOUDFLARE_ACCOUNT_ID" \
    --argjson idps "$idps" \
    --argjson emails "$emails" \
    '{
      name: $name,
      type: "self_hosted",
      destinations: [{type: "worker", worker_id: $worker_id}],
      allowed_idps: $idps,
      auto_redirect_to_identity: false,
      session_duration: "24h",
      policies: [{
        name: $policy,
        decision: "allow",
        include: ([{cloudflare_account_member: {account_id: $account_id}}] + ($emails | map({email: {email: .}})))
      }]
    }'
}

# アプリ一覧 ($1) と望むアプリ ($2) を比べ、「動作<TAB>詳細」を返す。
# アプリ名の括弧内のリポジトリを持ち主とみなし、ほかのリポジトリのアプリには触らない。
plan_app() {
  jq -r --argjson desired "$2" --arg repo "$GITHUB_REPOSITORY" --arg worker "$worker_name" '
    # API が足す項目と並び順の違いを無視して比べるための形
    def norm: {
      name, type,
      destinations: [.destinations[]? | {type, worker_id, overrides: (.overrides // [])}],
      allowed_idps: ((.allowed_idps // []) | sort),
      auto_redirect_to_identity, session_duration,
      policies: [.policies[]? | {
        name, decision,
        reusable: (.reusable // false),
        include: ((.include // []) | sort),
        exclude: (.exclude // []),
        require: (.require // [])
      }]
    };
    def owner: ((.name // "") | capture("\\((?<repo>[^()]+)\\)$").repo | ascii_downcase) // "";
    $desired.destinations[0].worker_id as $id
    | [.result[] | select(any(.destinations[]?; .type == "worker" and .worker_id == $id))]
    | if length == 0 then "create"
      elif length > 1 then
        "conflict\t\(length) Access applications protect Worker \($worker): \(map(.name) | join(", ")). Delete all of them except \"\($desired.name)\"."
      elif (.[0] | owner) != ($repo | ascii_downcase) then
        "conflict\tWorker \($worker) is protected by the Access application \"\(.[0].name)\", which this action did not create from \($repo). Set another worker_name, or delete that application."
      elif (.[0] | norm) == ($desired | norm) then "none\t\(.[0].id)"
      else "update\t\(.[0].id)"
      end
  ' <<<"$1"
}

cf_api GET /access/apps
jq -e 'any(.result[]; any(.destinations[]?; .type == "all_workers"))' <<<"$response" >/dev/null \
  || fail "No Access application protects all Workers in this account. Do the one-time account setup first: $setup_url"
apps=$response

cf_api GET /access/identity_providers
idps=$(jq -c '[("cloudflare", "onetimepin") as $type | first(.result[] | select(.type == $type) | .id)]' <<<"$response")
[ "$(jq length <<<"$idps")" = 2 ] \
  || fail "Access needs both the Cloudflare and the One-time PIN login methods. Do the one-time account setup first: $setup_url"

cf_api GET /workers/subdomain
subdomain=$(jq -r '.result.subdomain // empty' <<<"$response")
[ -n "$subdomain" ] || fail "This account has no workers.dev subdomain. Do the one-time account setup first: $setup_url"
url="https://$worker_name.$subdomain.workers.dev"

# 既存の Worker なら、上書きする前に、ほかのリポジトリのサイトでないかを確かめる。
if cf_request GET "/workers/workers/$worker_name"; then
  desired=$(desired_app "$(jq -r .result.id <<<"$response")")
  plan=$(plan_app "$apps" "$desired")
  IFS=$'\t' read -r action detail <<<"$plan"
  [ "$action" != conflict ] || fail "$detail"
elif ! jq -e 'any(.errors[]?; .code == 10007)' <<<"$response" >/dev/null 2>&1; then
  cf_error "GET /workers/workers/$worker_name"
fi

# サイトリポジトリの wrangler 設定は読まない。preview_urls や routes のように、
# Access の守る範囲に関わる設定をこの action の外から入れさせないため。
config_dir="$RUNNER_TEMP/cloudflare-workers-site-deploy"
mkdir -p "$config_dir"
jq -n --arg name "$worker_name" --arg dir "$assets_dir" '{
  name: $name,
  compatibility_date: "2026-10-01",
  assets: {directory: $dir},
  workers_dev: true,
  preview_urls: false
}' >"$config_dir/wrangler.json"
# サイトリポジトリの package.json や .env を npx と wrangler に読ませないため、設定のあるディレクトリで動かす。
(cd "$config_dir" && npx --yes wrangler@4 deploy --config "$config_dir/wrangler.json")

cf_api GET "/workers/workers/$worker_name"
desired=$(desired_app "$(jq -r .result.id <<<"$response")")
cf_api GET /access/apps
plan=$(plan_app "$response" "$desired")
IFS=$'\t' read -r action detail <<<"$plan"
case $action in
  conflict) fail "$detail" ;;
  none) echo "The Access application is up to date." ;;
  create) cf_api POST /access/apps --data-binary @- <<<"$desired" ;;
  update) cf_api PUT "/access/apps/$detail" --data-binary @- <<<"$desired" ;;
esac

if [ "$action" != none ]; then
  # PUT で古いポリシーが置き換わるかを API の仕様から確かめられていないので、書いた結果を読み直す。
  cf_api GET /access/apps
  [ "$(plan_app "$response" "$desired" | cut -f1)" = none ] \
    || fail "After the $action, the Access application for Worker $worker_name does not match the desired state. Check it in Zero Trust > Access > Applications."
  echo "The Access application was ${action}d."
fi

echo "Allowed viewers: members of the Cloudflare account and $(jq length <<<"$emails") email addresses."
echo "::notice title=Deployed::$url"
{
  echo "worker_name=$worker_name"
  echo "url=$url"
} >>"$GITHUB_OUTPUT"
