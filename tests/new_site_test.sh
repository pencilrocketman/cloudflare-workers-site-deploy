#!/usr/bin/env bash
# scripts/new-site.sh を、tests/fake-bin の gh、curl、security を相手に動かす。
# git は本物を使い、GitHub のリポジトリの代わりに $gh の bare リポジトリへ push させて、push した中身を確かめる。
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
account=0123456789abcdef0123456789abcdef
token=keychain-token
cf=$work/cf
gh=$work/github
remote=$gh/octo/my-site.git
failures=0

# 空のリポジトリを clone したときのブランチ名が main にならない git でも、main に push することを確かめる。
cat >"$work/gitconfig" <<EOF
[user]
	name = Test
	email = test@example.com
[url "$gh/"]
	insteadOf = https://github.com/
[init]
	defaultBranch = master
[lsrefs]
	unborn = ignore
EOF
export GIT_CONFIG_GLOBAL=$work/gitconfig GIT_CONFIG_NOSYSTEM=1

reset() {
  rm -rf "$cf" "$gh" "$work/cwd" "$work/keychain"
  mkdir -p "$cf" "$gh" "$work/cwd" "$work/keychain"
  echo "[{\"id\": \"$account\", \"name\": \"Example\"}]" >"$cf/accounts.json"
  echo '[{"id": "app-all", "name": "All Workers", "type": "self_hosted", "destinations": [{"type": "all_workers"}]}]' >"$cf/apps.json"
  echo '[{"id": "idp-otp", "type": "onetimepin"}, {"id": "idp-cloudflare", "type": "cloudflare"}]' >"$cf/idps.json"
  echo octo >"$gh/login"
  echo "$token" >"$work/keychain/cloudflare-workers-site-deploy"
}

# octo/my-site を、visibility ($1) のリポジトリとして作る。$2 が push なら、利用者のファイルを push しておく。
make_repo() {
  mkdir -p "$gh/octo/my-site/variables"
  echo "$1" >"$gh/octo/my-site/visibility"
  git init -q --bare --initial-branch=main "$remote"
  if [ "${2:-}" = push ]; then
    git clone -q "$remote" "$work/seed" 2>/dev/null
    mkdir -p "$work/seed/.github/workflows" "$work/seed/public"
    echo "own workflow" >"$work/seed/.github/workflows/deploy.yml"
    echo "own page" >"$work/seed/public/index.html"
    git -C "$work/seed" add . && git -C "$work/seed" commit -q -m seed && git -C "$work/seed" push -q origin HEAD:main
    rm -rf "$work/seed"
  fi
}

new_site() {
  : >"$gh/calls"
  : >"$cf/requests"
  : >"$cf/argv"
  status=0
  (
    cd "$work/cwd"
    unset CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID
    export PATH="$root/tests/fake-bin:$PATH" FAKE_CF="$cf" FAKE_GH="$gh" FAKE_KEYCHAIN="$work/keychain" FAKE_RAW="$work/raw"
    # README のとおり bash <(curl ...) で実行したときは、スクリプトの隣に templates が無い。
    if [ -n "${via_url:-}" ]; then
      bash <(cat "$root/scripts/new-site.sh") "$@"
    else
      bash "$root/scripts/new-site.sh" "$@"
    fi
  ) \
    >"$work/log" 2>&1 || status=$?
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
not_logged() { ! logged "$1"; }
called_nothing() { [ ! -s "$cf/requests" ] && [ ! -s "$gh/calls" ]; }
# gh の呼び出しのうち、GitHub の状態を変えるもの
writes() { grep -E '^(repo create|repo clone|secret set|variable set|workflow run) ' "$gh/calls" || true; }
writes_are() { [ "$(writes)" = "$1" ]; }
wrote_nothing() { [ -z "$(writes)" ]; }
token_not_in_arguments() { ! grep -qF -- "$token" "$gh/calls" "$cf/argv"; }
secret_is() { [ "$(cat "$gh/octo/my-site/secrets/$1")" = "$2" ]; }
variable_is() { [ "$(cat "$gh/octo/my-site/variables/$1")" = "$2" ]; }
visibility_is() { [ "$(cat "$gh/octo/my-site/visibility")" = "$1" ]; }
pushed_file_is() { git --git-dir="$remote" show "main:$1" | cmp -s - "$2"; }
not_pushed() { ! git --git-dir="$remote" cat-file -e "main:$1" 2>/dev/null; }
main_is() { [ "$(git --git-dir="$remote" rev-parse main)" = "$1" ]; }

reset
new_site my-site a@example.com not-an-email
check "invalid email: fails" failed
check "invalid email: names the address" logged "not-an-email"
check "invalid email: calls nothing" called_nothing

reset
rm "$work/keychain/cloudflare-workers-site-deploy"
new_site my-site
check "no token: fails" failed
check "no token: shows how to save it in the keychain" \
  logged "security add-generic-password -U -a \"\$USER\" -s cloudflare-workers-site-deploy -w \"\$(pbpaste)\""
check "no token: points to the setup" logged "#アカウントの初回準備"
check "no token: calls nothing" called_nothing

reset
# ダッシュボードで「Previews only」を選んだときのアプリ
echo '[{"id": "app-previews", "name": "Previews", "destinations": [{"type": "all_preview_workers"}]}]' >"$cf/apps.json"
new_site my-site
check "account-wide app for previews only: fails" failed
check "account-wide app for previews only: points to the setup" logged "#アカウントの初回準備"
check "account-wide app for previews only: writes nothing to GitHub" wrote_nothing

reset
echo '[{"id": "idp-cloudflare", "type": "cloudflare"}]' >"$cf/idps.json"
new_site my-site
check "no One-time PIN login method: fails" failed
check "no One-time PIN login method: writes nothing to GitHub" wrote_nothing

reset
new_site my-site B@example.com a@example.com
check "new repository: succeeds" succeeded
check "new repository: writes to GitHub in this order" writes_are "repo create octo/my-site --private
secret set CLOUDFLARE_API_TOKEN --repo octo/my-site
variable set CLOUDFLARE_ACCOUNT_ID --repo octo/my-site --body $account
repo clone octo/my-site my-site"
check "new repository: is private" visibility_is private
check "new repository: has the token from the keychain" secret_is CLOUDFLARE_API_TOKEN "$token"
check "new repository: never passes the token as an argument" token_not_in_arguments
check "new repository: does not print the token" not_logged "$token"
check "new repository: has the account ID" variable_is CLOUDFLARE_ACCOUNT_ID "$account"
printf '%s\n' "# Email addresses that can view the site with a one-time PIN, one per line." \
  "# Members of the Cloudflare account can always view the site." B@example.com a@example.com >"$work/emails"
check "new repository: main has the emails one per line" pushed_file_is allowed-emails.txt "$work/emails"
check "new repository: main has the workflow template" pushed_file_is .github/workflows/deploy.yml "$root/templates/deploy.yml"
check "new repository: main has the placeholder page" pushed_file_is public/index.html "$root/templates/index.html"
check "new repository: leaves a clone in ./my-site" [ -f "$work/cwd/my-site/public/index.html" ]
check "new repository: prints the site URL" logged "Site: https://my-site.example.workers.dev"
check "new repository: prints the push run" logged "Run: https://github.com/octo/my-site/actions/runs/1001 (success)"
pushed=$(git --git-dir="$remote" rev-parse main)

new_site my-site B@example.com a@example.com
check "same command again: fails" failed
check "same command again: says to edit the file" logged "edit allowed-emails.txt"
check "same command again: writes nothing to GitHub" wrote_nothing

new_site my-site
check "again without emails: succeeds" succeeded
check "again without emails: only sets the values and dispatches" writes_are "secret set CLOUDFLARE_API_TOKEN --repo octo/my-site
variable set CLOUDFLARE_ACCOUNT_ID --repo octo/my-site --body $account
workflow run deploy.yml --repo octo/my-site"
check "again without emails: pushes nothing" main_is "$pushed"
check "again without emails: prints the dispatched run" logged "Run: https://github.com/octo/my-site/actions/runs/2001 (success)"

touch "$gh/octo/my-site/slow-runs"
new_site my-site
check "run that shows up late: waits for it" logged "Run: https://github.com/octo/my-site/actions/runs/2002 (success)"

reset
make_repo private push
own=$(git --git-dir="$remote" rev-parse main)
new_site octo/my-site c@example.com
check "existing repository with emails: fails" failed
check "existing repository with emails: says to edit the file" logged "edit allowed-emails.txt"
check "existing repository with emails: writes nothing to GitHub" wrote_nothing

new_site octo/my-site
check "existing repository: succeeds" succeeded
check "existing repository: sets the values and dispatches" writes_are "secret set CLOUDFLARE_API_TOKEN --repo octo/my-site
variable set CLOUDFLARE_ACCOUNT_ID --repo octo/my-site --body $account
workflow run deploy.yml --repo octo/my-site"
check "existing repository: keeps its files" main_is "$own"
check "existing repository: prints the site URL" logged "Site: https://my-site.example.workers.dev"

touch "$gh/octo/my-site/run-fails"
new_site octo/my-site
check "failed run: fails" failed
check "failed run: names the run" logged "The deploy run did not succeed: https://github.com/octo/my-site/actions/runs/2002"

reset
make_repo public push
new_site octo/my-site a@example.com
check "public repository: fails" failed
check "public repository: says so" logged "octo/my-site is public"
check "public repository: writes nothing to GitHub" wrote_nothing

reset
make_repo private
new_site my-site
check "empty repository: succeeds" succeeded
check "empty repository: does not create it again" writes_are "secret set CLOUDFLARE_API_TOKEN --repo octo/my-site
variable set CLOUDFLARE_ACCOUNT_ID --repo octo/my-site --body $account
repo clone octo/my-site my-site"
check "empty repository: main has the workflow template" pushed_file_is .github/workflows/deploy.yml "$root/templates/deploy.yml"
head -n 2 "$work/emails" >"$work/no-emails"
check "empty repository without emails: main has the file with only the comments" pushed_file_is allowed-emails.txt "$work/no-emails"

reset
make_repo private
git clone -q https://github.com/octo/my-site.git "$work/cwd/my-site" 2>/dev/null
mkdir "$work/cwd/my-site/public"
echo "own page" >"$work/own-page.html"
cp "$work/own-page.html" "$work/cwd/my-site/public/index.html"
echo "draft" >"$work/cwd/my-site/notes.txt"
new_site my-site
check "empty repository with a clone: succeeds" succeeded
check "empty repository with a clone: does not clone again" writes_are "secret set CLOUDFLARE_API_TOKEN --repo octo/my-site
variable set CLOUDFLARE_ACCOUNT_ID --repo octo/my-site --body $account"
check "empty repository with a clone: does not overwrite the page" pushed_file_is public/index.html "$work/own-page.html"
check "empty repository with a clone: main has the workflow template" pushed_file_is .github/workflows/deploy.yml "$root/templates/deploy.yml"
check "empty repository with a clone: pushes no other file" not_pushed notes.txt

reset
mkdir "$work/cwd/my-site"
new_site my-site
check "unrelated ./my-site: fails" failed
check "unrelated ./my-site: writes nothing to GitHub" wrote_nothing

from_url() {
  via_url=1 new_site "$@"
}
raw_files_are() { [ "$(cat "$cf/raw" 2>/dev/null)" = "$1" ]; }

reset
rm -rf "$work/raw" && mkdir -p "$work/raw/templates"
echo "workflow on main" >"$work/raw/templates/deploy.yml"
echo "page on main" >"$work/raw/templates/index.html"
from_url my-site a@example.com
check "run from the URL: succeeds" succeeded
check "run from the URL: downloads both templates from main" raw_files_are "https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/templates/deploy.yml
https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/templates/index.html"
check "run from the URL: main has the downloaded workflow" pushed_file_is .github/workflows/deploy.yml "$work/raw/templates/deploy.yml"
check "run from the URL: main has the downloaded page" pushed_file_is public/index.html "$work/raw/templates/index.html"

reset
rm -rf "$work/raw" && mkdir -p "$work/raw/templates"
from_url my-site a@example.com
check "run from the URL, download fails: fails" failed
check "run from the URL, download fails: writes nothing to GitHub" wrote_nothing

reset
make_repo private push
rm -rf "$work/raw" && mkdir -p "$work/raw/templates"
from_url my-site
check "run from the URL, repository with files: succeeds without downloading" succeeded

if [ "$failures" -ne 0 ]; then
  echo "$failures checks failed"
  exit 1
fi
