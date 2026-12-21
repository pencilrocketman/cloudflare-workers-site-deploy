#!/usr/bin/env bash
# Called by action.yml, which passes the inputs as environment variables.
set -euo pipefail

setup_url="https://github.com/pencilrocketman/cloudflare-workers-site-deploy#first-time-account-setup"

fail() {
  echo "::error::$*" >&2
  exit 1
}

# A public repository already exposes the files themselves, so treat it as a misconfiguration and stop.
[ "${REPO_PRIVATE:-}" = true ] \
  || fail "This action deploys only from a private repository (github.event.repository.private is '${REPO_PRIVATE:-}')."

# The account ID and the Worker name go into URLs, so restrict their format.
[[ $CLOUDFLARE_ACCOUNT_ID =~ ^[0-9a-f]{32}$ ]] \
  || fail "cloudflare_account_id must be 32 lowercase hexadecimal characters."

worker_name=$(printf '%s' "${INPUT_WORKER_NAME:-${GITHUB_REPOSITORY#*/}}" \
  | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9-]+/-/g; s/^-+//; s/-+$//')
[[ $worker_name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || fail "worker_name '$worker_name' must be 1 to 63 characters of a-z, 0-9, and '-'."

assets_dir="$GITHUB_WORKSPACE/$INPUT_ASSETS_DIR"
[ -d "$assets_dir" ] \
  || fail "assets_dir '$INPUT_ASSETS_DIR' does not exist. Check out the repository and build the site before this action."

# Returns 1 if directory $1 is assets_dir or inside it, where the site would serve its files.
outside_assets_dir() {
  case "$(cd "$1" && pwd -P)/" in "$(cd "$assets_dir" && pwd -P)"/*) return 1 ;; esac
}

# The people who can log in with a PIN are listed in allowed-emails.txt at the root of the site repository, one per line.
emails_file="$GITHUB_WORKSPACE/allowed-emails.txt"
file_emails=
if [ -f "$emails_file" ]; then
  # Inside assets_dir every allowed viewer could read the addresses.
  outside_assets_dir "$GITHUB_WORKSPACE" \
    || fail "allowed-emails.txt is inside assets_dir '$INPUT_ASSETS_DIR', so the site would serve it. Deploy another directory."
  file_emails=$(cat "$emails_file")
fi

emails=$(jq -cn --arg s "$file_emails" \
  '[$s | splits("\n") | gsub("^\\s+|\\s+$"; "") | select(length > 0 and (startswith("#") | not)) | ascii_downcase] | unique')
invalid=$(jq -r 'map(select(test("^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$") | not)) | join(", ")' <<<"$emails")
[ -z "$invalid" ] || fail "allowed-emails.txt has invalid addresses: $invalid"

main=${INPUT_MAIN:+$GITHUB_WORKSPACE/$INPUT_MAIN}
if [ -n "$main" ]; then
  [ -f "$main" ] || fail "main '$INPUT_MAIN' does not exist."
  outside_assets_dir "$(dirname "$main")" \
    || fail "main '$INPUT_MAIN' is inside assets_dir '$INPUT_ASSETS_DIR', so the site would serve it. Move it out of assets_dir."
fi

database=$INPUT_D1_DATABASE
migrations_dir="$GITHUB_WORKSPACE/migrations"
if [ -n "$database" ]; then
  [ -n "$main" ] || fail "d1_database needs main, the Worker script that uses the database."
  # The name goes into a URL.
  [[ $database =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] \
    || fail "d1_database '$database' must be 1 to 64 characters of a-z, 0-9, '_', and '-', starting with a letter or digit."
  [ ! -d "$migrations_dir" ] || outside_assets_dir "$migrations_dir" \
    || fail "migrations is inside assets_dir '$INPUT_ASSETS_DIR', so the site would serve it. Move it out of assets_dir."
fi

api_base="https://api.cloudflare.com/client/v4/accounts/$CLOUDFLARE_ACCOUNT_ID"

# Stores the response in $response and returns 1 unless success is true.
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

# Compares the app list ($1) with the desired app ($2) and prints "<action><TAB><detail>".
# The repository in the parentheses of the app name is its owner; apps of other repositories are left alone.
plan_app() {
  jq -r --argjson desired "$2" --arg repo "$GITHUB_REPOSITORY" --arg worker "$worker_name" '
    # Shape for comparing while ignoring the fields the API adds and differences in order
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

# Before overwriting an existing Worker, make sure it is not another repository's site.
if cf_request GET "/workers/workers/$worker_name"; then
  desired=$(desired_app "$(jq -r .result.id <<<"$response")")
  plan=$(plan_app "$apps" "$desired")
  IFS=$'\t' read -r action detail <<<"$plan"
  [ "$action" != conflict ] || fail "$detail"
elif ! jq -e 'any(.errors[]?; .code == 10007)' <<<"$response" >/dev/null 2>&1; then
  cf_error "GET /workers/workers/$worker_name"
fi

database_id=
if [ -n "$database" ]; then
  # The name parameter searches, so it can also return other databases whose names contain this one.
  cf_api GET "/d1/database?name=$database"
  database_id=$(jq -r --arg name "$database" 'first(.result[] | select(.name == $name) | .uuid)' <<<"$response")
  if [ -z "$database_id" ]; then
    cf_api POST /d1/database --data-binary @- <<<"$(jq -cn --arg name "$database" '{name: $name}')"
    database_id=$(jq -r .result.uuid <<<"$response")
    echo "Created the D1 database $database."
  fi
fi

# The site repository's wrangler config is never read, so that settings which affect what Access protects,
# such as preview_urls and routes, cannot come from outside this action.
config_dir="$RUNNER_TEMP/cloudflare-workers-site-deploy"
mkdir -p "$config_dir"
jq -n --arg name "$worker_name" --arg dir "$assets_dir" --arg main "$main" \
  --arg database "$database" --arg database_id "$database_id" --arg migrations_dir "$migrations_dir" '{
  name: $name,
  compatibility_date: "2026-10-01",
  assets: {directory: $dir},
  workers_dev: true,
  preview_urls: false
}
# Requests that match a file get it without running the script. The binding lets the script serve files for other paths.
| if $main == "" then . else .main = $main | .assets.binding = "ASSETS" end
| if $database == "" then . else .d1_databases = [{
    binding: "DB", database_name: $database, database_id: $database_id, migrations_dir: $migrations_dir
  }] end' >"$config_dir/wrangler.json"
# Run from the config's directory so that npx and wrangler don't read the site repository's package.json or .env.
# Migrate first, so that the new script never runs against the old schema.
if [ -n "$database" ] && [ -d "$migrations_dir" ]; then
  (cd "$config_dir" && npx --yes wrangler@4 d1 migrations apply "$database" --remote --config "$config_dir/wrangler.json")
fi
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
  # The API docs don't confirm that PUT replaces the old policies, so read back what was written.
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
