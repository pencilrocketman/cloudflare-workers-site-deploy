#!/usr/bin/env bash
# Runs scripts/delete-site.sh against the fake curl and security in tests/fake-bin.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
account=0123456789abcdef0123456789abcdef
token=keychain-token
cf=$work/cf
failures=0

all_workers='{"id": "app-all", "name": "All Workers", "destinations": [{"type": "all_workers"}]}'
my_site_app='{"id": "app-my", "name": "my-site (octo/my-site)", "destinations": [{"type": "worker", "worker_id": "worker-my"}]}'
other_app='{"id": "app-other", "name": "my-site-2 (octo/my-site-2)", "destinations": [{"type": "worker", "worker_id": "worker-other"}]}'

reset() {
  rm -rf "$cf" "$work/keychain"
  mkdir -p "$cf" "$work/keychain"
  echo "[{\"id\": \"$account\", \"name\": \"Example\"}]" >"$cf/accounts.json"
  echo "[$all_workers, $my_site_app, $other_app]" >"$cf/apps.json"
  echo '{"my-site": "worker-my", "my-site-2": "worker-other"}' >"$cf/workers.json"
  echo "$token" >"$work/keychain/cloudflare-workers-site-deploy"
}

# Passes stdin ($answer) as the answer to the confirmation.
delete_site() {
  : >"$cf/requests"
  : >"$cf/argv"
  status=0
  printf '%s\n' "${answer:-}" | env -u CLOUDFLARE_API_TOKEN -u CLOUDFLARE_ACCOUNT_ID \
    PATH="$root/tests/fake-bin:$PATH" FAKE_CF="$cf" FAKE_KEYCHAIN="$work/keychain" \
    bash "$root/scripts/delete-site.sh" "$@" >"$work/log" 2>&1 || status=$?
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
logged() { grep -qF -- "$1" "$work/log"; }
deletes() { grep "^DELETE " "$cf/requests" | sed "s/ *$//" || true; }
deletes_are() { [ "$(deletes)" = "$1" ]; }
deleted_nothing() { [ -z "$(deletes)" ]; }
apps_are() { [ "$(jq -r '[.[].id] | join(",")' "$cf/apps.json")" = "$1" ]; }
workers_are() { [ "$(jq -r 'keys | join(",")' "$cf/workers.json")" = "$1" ]; }
token_not_in_arguments() { ! grep -qF -- "$token" "$cf/argv"; }

reset
answer=my-site delete_site my-site
check "confirmed: succeeds" succeeded
check "confirmed: deletes the app before the Worker" deletes_are "DELETE /access/apps/app-my
DELETE /workers/scripts/my-site"
check "confirmed: keeps the other apps" apps_are "app-all,app-other"
check "confirmed: keeps the other Worker" workers_are "my-site-2"
check "confirmed: lists what it deletes" logged "Access application: my-site (octo/my-site)"
check "confirmed: shows how to stop the next deploy" logged "gh workflow disable deploy.yml --repo octo/my-site"
check "confirmed: never passes the token as an argument" token_not_in_arguments

reset
answer=my-sit delete_site my-site
check "wrong confirmation: fails" failed
check "wrong confirmation: deletes nothing" deleted_nothing

reset
delete_site --yes my-site
check "--yes: deletes without asking" deletes_are "DELETE /access/apps/app-my
DELETE /workers/scripts/my-site"

reset
delete_site --yes my-site
delete_site --yes my-site
check "second run: succeeds" succeeded
check "second run: deletes nothing" deleted_nothing
check "second run: says there is nothing to delete" logged "Nothing to delete"

reset
echo '{"my-site-2": "worker-other"}' >"$cf/workers.json"
delete_site --yes my-site
check "Worker already deleted: deletes the app left behind" deletes_are "DELETE /access/apps/app-my"

reset
delete_site --yes My_Site
check "invalid name: fails" failed
check "invalid name: calls nothing" test ! -s "$cf/requests"

reset
echo "[{\"id\": \"$account\"}, {\"id\": \"fedcba9876543210fedcba9876543210\"}]" >"$cf/accounts.json"
delete_site --yes my-site
check "two accounts: fails" failed
check "two accounts: deletes nothing" deleted_nothing

if [ "$failures" -gt 0 ]; then
  echo "$failures failed"
  exit 1
fi
