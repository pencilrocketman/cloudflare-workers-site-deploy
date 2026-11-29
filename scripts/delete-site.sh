#!/usr/bin/env bash
# Deletes a site's Worker and its per-Worker Access app from Cloudflare. The site repository is left alone.
# Deletes only what is left, so every run ends in the same state.
set -euo pipefail

setup_url="https://github.com/pencilrocketman/cloudflare-workers-site-deploy#first-time-account-setup"
keychain_service=cloudflare-workers-site-deploy

fail() {
  echo "error: $*" >&2
  exit 1
}

yes=false
args=()
for arg; do
  case $arg in
    --yes) yes=true ;;
    *) args+=("$arg") ;;
  esac
done
[ ${#args[@]} -eq 1 ] || fail "usage: scripts/delete-site.sh [--yes] <worker_name>"
name=${args[0]}
[[ $name =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] \
  || fail "Worker name '$name' must be 1 to 63 characters of a-z, 0-9, and '-'."

token=${CLOUDFLARE_API_TOKEN:-}
[ -n "$token" ] || token=$(security find-generic-password -s "$keychain_service" -w 2>/dev/null) || true
[ -n "$token" ] || fail "No Cloudflare API token. Set CLOUDFLARE_API_TOKEN, or save it in the keychain: $setup_url"

# Stores the response in $response and returns 1 unless success is true. The token goes to curl on stdin.
cf_request() {
  response=$(printf 'Authorization: Bearer %s\n' "$token" | curl -sS -X "$1" -H @- "https://api.cloudflare.com/client/v4$2") \
    || fail "Could not reach the Cloudflare API ($1 $2)."
  jq -e '.success == true' <<<"$response" >/dev/null 2>&1
}

cf_error() {
  fail "Cloudflare API error ($1): $(jq -r '[.errors[]? | "\(.code) \(.message)"] | join("; ")' <<<"$response" 2>/dev/null || echo "${response:0:500}")"
}

cf_api() {
  cf_request "$@" || cf_error "$1 $2"
}

account_id=${CLOUDFLARE_ACCOUNT_ID:-}
if [ -z "$account_id" ]; then
  cf_api GET /accounts
  count=$(jq '.result_info.total_count // (.result | length)' <<<"$response")
  [ "$count" = 1 ] || fail "The token can access $count Cloudflare accounts, not 1. Set CLOUDFLARE_ACCOUNT_ID to the account of the site."
  account_id=$(jq -r '.result[0].id' <<<"$response")
fi
[[ $account_id =~ ^[0-9a-f]{32}$ ]] || fail "CLOUDFLARE_ACCOUNT_ID must be 32 lowercase hexadecimal characters."
account=/accounts/$account_id

worker_id=
if cf_request GET "$account/workers/workers/$name"; then
  worker_id=$(jq -r '.result.id' <<<"$response")
elif ! jq -e 'any(.errors[]?; .code == 10007)' <<<"$response" >/dev/null; then
  cf_error "GET $account/workers/workers/$name"
fi

# Even if the Worker was already deleted in the dashboard, find the app by the name the action gave it and delete it.
cf_api GET "$account/access/apps"
apps=$(jq -c --arg id "$worker_id" --arg prefix "$name (" '
  [.result[] | select(any(.destinations[]?; .type == "worker")
    and (any(.destinations[]?; .type == "worker" and .worker_id == $id) or (.name | startswith($prefix))))
  | {id, name}]' <<<"$response")

if [ -z "$worker_id" ] && [ "$apps" = '[]' ]; then
  echo "Nothing to delete: no Worker named $name and no Access application for it."
  exit 0
fi

echo "This deletes from Cloudflare:"
[ -z "$worker_id" ] || echo "  Worker: $name"
jq -r '.[] | "  Access application: \(.name)"' <<<"$apps"
if [ "$yes" != true ]; then
  printf 'Type the Worker name to confirm: '
  read -r answer || answer=
  [ "$answer" = "$name" ] || fail "Not confirmed. Nothing was deleted."
fi

# Delete the app first. If deleting the Worker then fails, the account-wide app still protects it.
for app_id in $(jq -r '.[].id' <<<"$apps"); do
  cf_api DELETE "$account/access/apps/$app_id"
done
[ -z "$worker_id" ] || cf_api DELETE "$account/workers/scripts/$name"

echo "Deleted."
# The parentheses in the deleted app's name hold the repository that deployed it.
for repo in $(jq -r '.[].name | capture("\\((?<r>[^()]+/[^()]+)\\)$").r' <<<"$apps"); do
  echo "The next deploy from $repo creates the site again. To stop it, run: gh workflow disable deploy.yml --repo $repo"
done
