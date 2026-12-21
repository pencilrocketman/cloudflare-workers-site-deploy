# cloudflare-workers-site-deploy

English | [日本語](README.ja.md) | [简体中文](README.zh-CN.md)

A GitHub Action that deploys the static files in a private GitHub repository as a Cloudflare Worker protected by Cloudflare Access. It can also deploy a Worker script with them and bind a D1 database to it.

Only these people can view a deployed site:

- Members of the Cloudflare account. They log in with their Cloudflare account.
- People whose email address is in the site repository's `allowed-emails.txt`. They log in with a PIN sent to their email.

Entering any other email address on the login page sends no PIN. There is no option to make a site viewable by everyone.

## How it works

It uses Access apps at two levels:

- The account-wide app limits who can view any Worker to members of the Cloudflare account. You create it by hand, once per account.
- The per-Worker app lets account members and the allowed email addresses view that Worker. The action creates or updates it on every deploy.

A per-Worker app takes precedence over the account-wide app. While a Worker has no per-Worker app yet, or after it was deleted, the account-wide app protects the Worker, so the site is never open to everyone.

The action runs these steps:

1. Checks that it runs from a private repository and that the inputs are well-formed.
2. Checks that the account-wide app and the two login methods (Cloudflare and One-time PIN) exist. If not, it stops without deploying.
3. If a Worker with the same name belongs to another repository, it stops without deploying.
4. With `d1_database`, finds the D1 database by name and creates it if missing. If there is a `migrations` directory, it applies the migrations in it.
5. Generates the wrangler config and deploys. It ignores the site repository's wrangler config and turns preview URLs off.
6. Creates or updates the per-Worker app, then reads it back to confirm it matches. If the app already matches, it writes nothing.

## First-time account setup

Once per Cloudflare account, put the account in the state below. This README doesn't cover how to do it in the dashboard; see the Cloudflare docs.

Before deploying, `scripts/new-site.sh` uses the token from step 5 to check through the API that items 2 to 4 exist. If anything is missing, it stops without writing anything to GitHub. It doesn't check what each one contains, such as who is allowed.

### 1. Enable Zero Trust

Access is a Zero Trust feature, so enable Zero Trust on the account. The Free plan is enough (up to 50 users). Signing up for the Free plan still requires a payment method.

### 2. Have a workers.dev subdomain

Site URLs look like `https://<worker name>.<subdomain>.workers.dev`.

### 3. Protect all Workers with Access

Create one Access app that covers every Worker in the account and allows only members of the Cloudflare account. It must cover the production URLs. With an app that covers only preview URLs, the action stops without deploying.

With this app in place, a new Worker is protected from the moment it is created. The action creates the per-Worker app and adds the allowed email addresses there.

### 4. Set up two login methods

Add these two Access login methods (identity providers):

- Cloudflare, set up so that only account members can log in.
- One-time PIN, which logs in with a PIN sent by email.

### 5. Create an API token

Create a custom token with these permissions:

| Type | Permission |
|---|---|
| Account | Workers Scripts: Edit |
| Account | Access: Apps and Policies: Edit |
| Account | Access: Organizations, Identity Providers, and Groups: Read |
| Account | D1: Edit |

D1: Edit is needed only if a site sets `d1_database`. Limit the token to the account you deploy to.

One token per account is enough. Register the same token in every site repository.

This token can change every Worker and all Access settings in the account, and with D1: Edit every D1 database too. Anyone who can write to a site repository can use the token through a workflow, so give write access only to people you trust. To let someone just view a site, add them to `allowed-emails.txt`.

### 6. Save the token in the keychain (macOS)

`scripts/new-site.sh` reads the token from the keychain. Copy the token, then run:

```sh
security add-generic-password -U -a "$USER" -s cloudflare-workers-site-deploy -w "$(pbpaste)"
```

When you create a new token, save it again with the same command. Then run `scripts/new-site.sh` for each site repository to update its secret to the new token.

## Using it in a site repository

One run of `scripts/new-site.sh` takes a site from creating the repository to deploying it. It is meant for macOS.

It uses `gh`, `git` and `jq`. Log in to GitHub with `gh auth login` first.

You don't need to clone this repository. Change to the directory where the site repository should go and run the script straight from GitHub, passing the site repository's name:

```sh
cd ~/src
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/new-site.sh) my-site
```

Every run uses the script and the `templates` files on this repository's `main`.

The script runs these steps:

1. Checks that the first-time account setup is done. If not, it stops without writing anything to GitHub.
2. Creates the private repository `<owner>/my-site` if it doesn't exist. The owner is the GitHub user logged in with gh. If a public repository with that name exists, it stops.
3. Sets the secret `CLOUDFLARE_API_TOKEN` and the variable `CLOUDFLARE_ACCOUNT_ID`.
4. If the site repository is empty, clones it to `./my-site`, adds [`templates/deploy.yml`](templates/deploy.yml), an empty `allowed-emails.txt` and a placeholder page `public/index.html`, and pushes to `main`. If `./my-site` exists and is not a clone of that site repository, it stops. If the site repository has files, it leaves them alone and runs the workflow.
5. Waits for the deploy to finish and prints the site URL. If the deploy fails, it prints the URL of the workflow run and stops.

If it stops partway, run the same command again. It doesn't recreate what exists and creates only what is missing.

A new site can be viewed only by members of the Cloudflare account. To show it to others, add their email addresses to `allowed-emails.txt` and push, as in [Changing who can view a site](#changing-who-can-view-a-site).

You can also:

- Create the site repository in an organization by adding the owner, as in `my-org/my-site`.
- Skip the keychain by putting the token in the environment variable `CLOUDFLARE_API_TOKEN`.
- If the token can use more than one account, put the account ID to deploy to in the environment variable `CLOUDFLARE_ACCOUNT_ID`.

To update a site, push to the site repository's `main`. For a site that needs a build, build it between `actions/checkout` and this action in `.github/workflows/deploy.yml`, and set `assets_dir` to the output directory.

### Changing who can view a site

In `allowed-emails.txt` at the root of the site repository, write the email addresses that can log in with a PIN, one per line. Lines starting with `#` and blank lines are skipped.

```text
# Family
alice@example.com
bob@example.com
```

Push the change to `main`, and that deploy updates Access. People whose address you removed can no longer log in. People already logged in may keep viewing until their session ends (at most 24 hours).

If `allowed-emails.txt` is inside `assets_dir`, the site would serve it, so the action stops without deploying. With `assets_dir: .`, move the files to deploy into another directory.

### Using a Worker script and a D1 database

When a site needs more than static files, set `main` to its Worker script, such as `src/index.ts`. A request for a path that matches a file in `assets_dir` gets that file without running the script. Other requests run the script, which can serve the static files through `env.ASSETS`.

To keep data, also set `d1_database` to a database name. The script uses the database as `env.DB`. If the database doesn't exist, the action creates it. Put SQL migrations in `migrations` at the root of the site repository; before each deploy, the action applies the ones not applied yet with `wrangler d1 migrations apply`. If a migration fails, the action stops without deploying.

```yaml
      - uses: pencilrocketman/cloudflare-workers-site-deploy@v1
        with:
          cloudflare_api_token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          cloudflare_account_id: ${{ vars.CLOUDFLARE_ACCOUNT_ID }}
          main: src/index.ts
          d1_database: my-site
```

If `main` or `migrations` is inside `assets_dir`, the site would serve it, so the action stops without deploying.

### inputs

| Name | Required | Default | Description |
|---|---|---|---|
| `cloudflare_api_token` | yes | | Cloudflare API token |
| `cloudflare_account_id` | yes | | Cloudflare account ID |
| `assets_dir` | | `public` | Directory to deploy, relative to the workspace |
| `worker_name` | | repository name | Worker name. Lowercased, with characters other than letters, digits and hyphens replaced by hyphens |
| `main` | | none | Worker script, relative to the workspace. Must be outside `assets_dir` |
| `d1_database` | | none | Name of the D1 database to bind as `env.DB`: lowercase letters, digits, `_` and `-`. Needs `main` |

### outputs

| Name | Description |
|---|---|
| `worker_name` | Name of the deployed Worker |
| `url` | Site URL |

## Deleting a site

Run `scripts/delete-site.sh` with a Worker name to delete that Worker and its per-Worker app from Cloudflare. Unless you set `worker_name`, the Worker name is the site repository's name.

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/delete-site.sh) my-site
```

It shows what it will delete, then asks you to type the Worker name. It deletes only if you type the same name. Add `--yes` to skip the confirmation. It reads the token and account ID from the same places as `scripts/new-site.sh`.

It leaves the site repository alone. While the site repository exists, the next push deploys the site again. To stop deploys, run the `gh workflow disable deploy.yml --repo <owner>/my-site` the script prints, or delete the site repository.

If you already deleted the Worker in the dashboard, the script still finds the app by its name and deletes it. If nothing is left, it does nothing.

It doesn't delete the D1 database, so the data stays. If you no longer need it, delete it in the Cloudflare dashboard.

## Notes

- A per-Worker app is named `<worker name> (<owner>/<repo>)`. The action identifies the app's owner by the repository in the parentheses, and doesn't deploy to a Worker that another repository's app protects.
- If you rename the repository while `worker_name` is set, the parentheses in the app name still hold the old name, so the deploy stops. In the Cloudflare dashboard, change the repository in the app name's parentheses to the new name, or delete the app, then run again. Without `worker_name`, a new Worker with the new name is created, and the old Worker and app remain.
- The action manages the per-Worker app. Changes made in the dashboard are reverted on the next deploy.
- If a Worker has two or more per-Worker apps, the deploy stops. Delete all but one.
- Sites that set the same `d1_database` share one database. Give each site its own name.
- `assets_dir: .` deploys the whole repository. To exclude `.github` and the like, put a `.assetsignore` in that directory.

## Versions

Reference the action by a major version tag such as `@v1`. Incompatible changes are released under a new major version.
