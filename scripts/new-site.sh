#!/usr/bin/env bash
# Creates a private site repository, sets the secret and variable the deploy needs, and waits for the deploy.
# Reads the current state first and creates only what is missing, so every run ends in the same state.
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd -P)
# When run from its GitHub URL with bash <(curl ...), templates is not next to the script, so it is fetched from main later.
templates=$root/templates
[ -f "$templates/deploy.yml" ] || templates=
setup_url="https://github.com/pencilrocketman/cloudflare-workers-site-deploy#first-time-account-setup"
keychain_service=cloudflare-workers-site-deploy

fail() {
  echo "error: $*" >&2
  exit 1
}

usage="usage: scripts/new-site.sh [<owner>/]<name> [--template trip]"
target='' template=''
while [ $# -gt 0 ]; do
  case $1 in
    --template)
      [ $# -ge 2 ] || fail "$usage"
      template=$2
      shift
      ;;
    --template=*) template=${1#*=} ;;
    -*) fail "$usage" ;;
    *)
      [ -z "$target" ] || fail "$usage"
      target=$1
      ;;
  esac
  shift
done
[ -n "$target" ] || fail "$usage"
case $target in
  */*) owner=${target%%/*} name=${target#*/} ;;
  *) owner='' name=$target ;;
esac

# The file in templates that becomes the site's first page
case $template in
  '') page=index.html ;;
  trip) page=trip.html ;;
  *) fail "Unknown template '$template'. The available template is: trip" ;;
esac

# The name is also the local directory name, so allow only the characters GitHub accepts and refuse names starting with . or -.
[[ $name =~ ^[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] \
  || fail "Repository name '$name' must be letters, digits, '_', '.', and '-', and must not start with '.' or '-'."
[ -z "$owner" ] || [[ $owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] \
  || fail "Owner '$owner' must be letters, digits, and '-'."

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

# Pass the header to curl on stdin so the token never appears on a command line.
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

# Check the same prerequisites as the action before writing to GitHub. The action is what enforces them; this only reports problems earlier.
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

# gh fails when the repository doesn't exist, so tell that case apart by NOT_FOUND in the response, not by the exit code.
# shellcheck disable=SC2016 # $owner and $name are GraphQL variables, not for the shell to expand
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

# Add the files to an empty repository and push, including when an earlier run stopped before pushing.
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

# Fetch them before writing to GitHub, and stop without creating anything if that fails.
if [ "$state" != filled ] && [ -z "$templates" ]; then
  templates=$(mktemp -d)
  trap 'rm -rf "$templates"' EXIT
  for file in deploy.yml "$page"; do
    curl -fsSL "https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/templates/$file" -o "$templates/$file" \
      || fail "Could not download templates/$file from GitHub."
  done
fi

if [ "$state" = missing ]; then
  gh repo create "$repo" --private
fi

# Set them before pushing, so the run the push starts can read the secret.
printf '%s' "$token" | gh secret set CLOUDFLARE_API_TOKEN --repo "$repo"
gh variable set CLOUDFLARE_ACCOUNT_ID --repo "$repo" --body "$account_id"

# Never overwrite a file that is already there.
add_file() {
  [ ! -e "$name/$2" ] || return 0
  mkdir -p "$(dirname "$name/$2")"
  cp "$templates/$1" "$name/$2"
}

latest_run() {
  gh run list --repo "$repo" "$@" --limit 1 --json databaseId --jq '.[0].databaseId // empty'
}

# Runs show up with a delay, so wait until a run other than $1 matches the filter ($2 onward).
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
  add_file "$page" public/index.html
  [ -z "$template" ] || cmp -s "$templates/$page" "$name/public/index.html" \
    || echo "note: ./$name already has public/index.html, so the $template template was not used."
  [ -e "$name/allowed-emails.txt" ] || : >"$name/allowed-emails.txt"
  git -C "$name" add .github/workflows/deploy.yml public/index.html allowed-emails.txt
  git -C "$name" diff --cached --quiet || git -C "$name" commit -q -m "Add the deploy workflow, an empty allowed-emails.txt, and the first page"
  # The workflow runs on pushes to main, so push to main whatever the cloned branch is called.
  git -C "$name" branch -M main
  git -C "$name" push -u origin main
  run_id=$(wait_for_run "" --commit "$(git -C "$name" rev-parse HEAD)")
else
  [ -z "$template" ] || echo "note: $repo already has files, so the $template template was not used."
  before=$(latest_run --workflow deploy.yml --event workflow_dispatch)
  gh workflow run deploy.yml --repo "$repo" >/dev/null
  run_id=$(wait_for_run "$before" --workflow deploy.yml --event workflow_dispatch)
fi

run_url=https://github.com/$repo/actions/runs/$run_id
echo "Waiting for the deploy run: $run_url"
gh run watch "$run_id" --repo "$repo" --exit-status --compact || fail "The deploy run did not succeed: $run_url"

# The action puts the site URL in a notice annotation. The deploy is already done, so not finding it is not a failure.
site_url=$(gh api "repos/$repo/actions/runs/$run_id/jobs" --jq '.jobs[].id' | while read -r job; do
  gh api "repos/$repo/check-runs/$job/annotations" --jq '.[] | select(.title == "Deployed") | .message'
done) || true
echo "Site: ${site_url:-not found in the notices of the run}"
echo "Run: $run_url (success)"
