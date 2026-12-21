#!/usr/bin/env bash
# Runs deploy.sh against the fake curl and npx in tests/fake-bin.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
account=0123456789abcdef0123456789abcdef
cf=$work/cf
failures=0
mkdir -p "$work/workspace/public" "$work/workspace/src" "$work/tmp"
echo 'export default {};' >"$work/workspace/src/index.ts"
emails_file=$work/workspace/allowed-emails.txt

all_workers_app='{"id": "app-all", "name": "All Workers", "type": "self_hosted", "destinations": [{"type": "all_workers"}]}'

reset_cf() {
  mkdir -p "$cf"
  echo "[$all_workers_app]" >"$cf/apps.json"
  echo '[{"id": "idp-otp", "type": "onetimepin"}, {"id": "idp-cloudflare", "type": "cloudflare"}]' >"$cf/idps.json"
  echo '{}' >"$cf/workers.json"
  echo '[]' >"$cf/d1.json"
  printf '# Viewers\n\nB@example.com\n a@example.com\na@example.com \n' >"$emails_file"
}

deploy() {
  : >"$cf/requests"
  : >"$work/output"
  status=0
  env PATH="$root/tests/fake-bin:$PATH" FAKE_CF="$cf" \
    REPO_PRIVATE=true GITHUB_REPOSITORY=octo/My_Site \
    CLOUDFLARE_API_TOKEN=secret-token CLOUDFLARE_ACCOUNT_ID=$account \
    INPUT_ASSETS_DIR=public INPUT_WORKER_NAME= INPUT_MAIN= INPUT_D1_DATABASE= \
    GITHUB_WORKSPACE="$work/workspace" RUNNER_TEMP="$work/tmp" GITHUB_OUTPUT="$work/output" \
    "$@" bash "$root/deploy.sh" >"$work/log" 2>&1 || status=$?
}

check() {
  local name=$1
  shift
  if "$@"; then
    echo "ok - $name"
  else
    echo "not ok - $name"
    sed 's/^/    /' "$work/log"
    failures=$((failures + 1))
  fi
}

failed() { [ "$status" -ne 0 ]; }
succeeded() { [ "$status" -eq 0 ]; }
no_requests() { [ ! -s "$cf/requests" ]; }
requested() { grep -q "^$1" "$cf/requests"; }
not_requested() { ! requested "$1"; }
logged() { grep -qF -- "$1" "$work/log"; }
not_logged() { ! logged "$1"; }
body_is() { [ "$(sed -n "s|^$1 ||p" "$cf/requests")" = "$(jq -cS . <<<"$2")" ]; }
config_is() { [ "$(jq -cS . "$cf/wrangler.json")" = "$(jq -cS . <<<"$1")" ]; }
# The first request that starts with $1 or $2 starts with $1, and $2 was requested too.
requested_before() { [[ $(grep -m1 -E "^($1|$2)" "$cf/requests") == "$1"* ]] && requested "$2"; }

created_app=$(cat <<EOF
{
  "name": "my-site (octo/My_Site)",
  "type": "self_hosted",
  "destinations": [{"type": "worker", "worker_id": "worker-my-site"}],
  "allowed_idps": ["idp-cloudflare", "idp-otp"],
  "auto_redirect_to_identity": false,
  "session_duration": "24h",
  "policies": [{
    "name": "my-site - allowed",
    "decision": "allow",
    "include": [
      {"cloudflare_account_member": {"account_id": "$account"}},
      {"email": {"email": "a@example.com"}},
      {"email": {"email": "b@example.com"}}
    ]
  }]
}
EOF
)
updated_app=$(jq '.policies[0].include = [.policies[0].include[0], {email: {email: "c@example.com"}}]' <<<"$created_app")

reset_cf
deploy REPO_PRIVATE=false
check "public repository: fails" failed
check "public repository: calls nothing" no_requests

reset_cf
deploy CLOUDFLARE_ACCOUNT_ID=not-an-account
check "invalid account ID: fails" failed
check "invalid account ID: calls nothing" no_requests

reset_cf
printf 'a@example.com\nnot-an-email\n' >"$emails_file"
deploy
check "invalid email: fails" failed
check "invalid email: names the address" logged "not-an-email"
check "invalid email: calls nothing" no_requests

reset_cf
# The app you get by choosing "Previews only" in the dashboard
echo '[{"id": "app-previews", "name": "Previews", "destinations": [{"type": "all_preview_workers"}]}]' >"$cf/apps.json"
deploy
check "account-wide app for previews only: fails" failed
check "account-wide app for previews only: points to the setup" logged "#first-time-account-setup"
check "account-wide app for previews only: does not deploy" not_requested "npx"

reset_cf
echo '[{"id": "idp-otp", "type": "onetimepin"}]' >"$cf/idps.json"
deploy
check "no Cloudflare login method: fails" failed
check "no Cloudflare login method: does not deploy" not_requested "npx"

reset_cf
deploy
check "new site: succeeds" succeeded
check "new site: deploys with the generated config" requested "npx --yes wrangler@4 deploy --config $work/tmp/"
check "new site: config has only the assets and workers.dev" config_is "{
  \"name\": \"my-site\",
  \"compatibility_date\": \"2026-10-01\",
  \"assets\": {\"directory\": \"$work/workspace/public\"},
  \"workers_dev\": true,
  \"preview_urls\": false
}"
check "new site: creates the app" body_is "POST /access/apps" "$created_app"
check "new site: outputs the URL" grep -qx "url=https://my-site.example.workers.dev" "$work/output"
check "new site: outputs the Worker name" grep -qx "worker_name=my-site" "$work/output"
check "new site: does not print the token" not_logged "secret-token"
check "new site: touches no D1 database" not_requested ".* /d1/"

deploy
check "same input again: succeeds" succeeded
check "same input again: writes no app" not_requested "P[OU]"

echo c@example.com >"$emails_file"
deploy
check "changed emails: succeeds" succeeded
check "changed emails: replaces the app" body_is "PUT /access/apps/app-1" "$updated_app"
check "changed emails: creates no app" not_requested "POST"

deploy GITHUB_REPOSITORY=someone/my-site
check "another repository: fails" failed
check "another repository: names the app" logged '"my-site (octo/My_Site)"'
check "another repository: does not deploy" not_requested "npx"
check "another repository: writes no app" not_requested "P[OU]"

reset_cf
echo '{"my-site": "worker-my-site"}' >"$cf/workers.json"
jq -c '. + [{id: "app-manual", name: "Hand-made", type: "self_hosted", destinations: [{type: "worker", worker_id: "worker-my-site"}]}]' \
  "$cf/apps.json" >"$cf/apps.tmp" && mv "$cf/apps.tmp" "$cf/apps.json"
deploy
check "app made by hand: fails" failed
check "app made by hand: does not deploy" not_requested "npx"

reset_cf
deploy
echo c@example.com >"$emails_file"
deploy FAKE_PUT_KEEPS_POLICIES=true
check "update that keeps old policies: fails" failed
check "update that keeps old policies: says so" logged "does not match the desired state"

reset_cf
rm "$emails_file"
deploy
check "no file: succeeds" succeeded
check "no file: allows only the account members" body_is "POST /access/apps" "$(jq '.policies[0].include |= .[:1]' <<<"$created_app")"

reset_cf
deploy INPUT_ASSETS_DIR=.
check "file inside assets_dir: fails" failed
check "file inside assets_dir: says the site would serve it" logged "the site would serve it"
check "file inside assets_dir: calls nothing" no_requests

reset_cf
deploy INPUT_MAIN=src/index.ts
check "Worker script: succeeds" succeeded
check "Worker script: config adds the script and binds the assets" config_is "{
  \"name\": \"my-site\",
  \"compatibility_date\": \"2026-10-01\",
  \"main\": \"$work/workspace/src/index.ts\",
  \"assets\": {\"directory\": \"$work/workspace/public\", \"binding\": \"ASSETS\"},
  \"workers_dev\": true,
  \"preview_urls\": false
}"
check "Worker script: creates the app" body_is "POST /access/apps" "$created_app"

reset_cf
deploy INPUT_MAIN=src/missing.ts
check "missing Worker script: fails" failed
check "missing Worker script: names it" logged "src/missing.ts"
check "missing Worker script: calls nothing" no_requests

reset_cf
deploy INPUT_ASSETS_DIR=src INPUT_MAIN=src/index.ts
check "Worker script inside assets_dir: fails" failed
check "Worker script inside assets_dir: says the site would serve it" logged "the site would serve it"
check "Worker script inside assets_dir: calls nothing" no_requests

migrate="npx --yes wrangler@4 d1 migrations apply"
wrangler_deploy="npx --yes wrangler@4 deploy"
database_config=$(cat <<EOF
{
  "name": "my-site",
  "compatibility_date": "2026-10-01",
  "main": "$work/workspace/src/index.ts",
  "assets": {"directory": "$work/workspace/public", "binding": "ASSETS"},
  "workers_dev": true,
  "preview_urls": false,
  "d1_databases": [{
    "binding": "DB",
    "database_name": "my-db",
    "database_id": "d1-1",
    "migrations_dir": "$work/workspace/migrations"
  }]
}
EOF
)
mkdir "$work/workspace/migrations"
echo 'CREATE TABLE groups (id INTEGER PRIMARY KEY);' >"$work/workspace/migrations/0001_groups.sql"

reset_cf
# The name search also returns this database, which is not the one asked for.
echo '[{"uuid": "d1-0", "name": "my-db-old"}]' >"$cf/d1.json"
deploy INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db
check "new database: succeeds" succeeded
check "new database: creates it" body_is "POST /d1/database" '{"name": "my-db"}'
check "new database: config binds it" config_is "$database_config"
check "new database: applies the migrations" requested "$migrate my-db --remote --config $work/tmp/"
check "new database: applies the migrations before deploying" requested_before "$migrate" "$wrangler_deploy"
check "new database: creates the app" body_is "POST /access/apps" "$created_app"

deploy INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db
check "same database again: succeeds" succeeded
check "same database again: creates no database" not_requested "POST /d1/"
check "same database again: binds the same database" config_is "$database_config"

reset_cf
deploy INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db FAKE_MIGRATIONS_FAIL=true
check "failed migration: fails" failed
check "failed migration: does not deploy" not_requested "$wrangler_deploy"

reset_cf
deploy INPUT_ASSETS_DIR=migrations INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db
check "migrations inside assets_dir: fails" failed
check "migrations inside assets_dir: says the site would serve it" logged "the site would serve it"
check "migrations inside assets_dir: calls nothing" no_requests

reset_cf
deploy
check "migrations without d1_database: succeeds" succeeded
check "migrations without d1_database: touches no D1 database" not_requested ".* /d1/"
check "migrations without d1_database: applies no migrations" not_requested "$migrate"

reset_cf
deploy
deploy GITHUB_REPOSITORY=someone/my-site INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db
check "database for another repository's Worker: fails" failed
check "database for another repository's Worker: creates no database" not_requested "POST /d1/"
check "database for another repository's Worker: runs no wrangler" not_requested "npx"

rm -r "$work/workspace/migrations"
reset_cf
deploy INPUT_MAIN=src/index.ts INPUT_D1_DATABASE=my-db
check "database without migrations: succeeds" succeeded
check "database without migrations: applies no migrations" not_requested "$migrate"
check "database without migrations: binds the database" config_is "$(jq '.d1_databases[0].database_id = "d1-0"' <<<"$database_config")"

reset_cf
deploy INPUT_D1_DATABASE=my-db
check "database without a Worker script: fails" failed
check "database without a Worker script: says it needs main" logged "needs main"
check "database without a Worker script: calls nothing" no_requests

reset_cf
deploy INPUT_MAIN=src/index.ts INPUT_D1_DATABASE='my-db&name=x'
check "invalid database name: fails" failed
check "invalid database name: calls nothing" no_requests

if [ "$failures" -ne 0 ]; then
  echo "$failures checks failed"
  exit 1
fi
