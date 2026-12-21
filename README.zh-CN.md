# cloudflare-workers-site-deploy

[English](README.md) | [日本語](README.ja.md) | 简体中文

这是一个 GitHub Action，把 private GitHub 仓库中的静态文件部署为受 Cloudflare Access 保护的 Cloudflare Worker。也可以同时部署 Worker 脚本，并为脚本绑定 D1 数据库。

部署后的网站只有以下人员可以查看：

- Cloudflare 账户的成员。使用 Cloudflare 账户登录。
- 邮箱地址写在网站仓库的 `allowed-emails.txt` 中的人。使用发送到邮箱的 PIN 登录。

在登录页面输入其他邮箱地址，不会收到 PIN。没有让所有人都能查看网站的选项。

## 工作原理

Access 应用分两层使用：

- 账户级应用把所有 Worker 的查看者限制为 Cloudflare 账户的成员。每个账户手动创建一次。
- Worker 级应用让账户成员和允许的邮箱地址的人查看该 Worker。action 在每次部署时创建或更新它。

Worker 级应用优先于账户级应用。Worker 级应用尚不存在或被删除时，账户级应用会保护该 Worker，因此网站不会变成所有人都能查看的状态。

action 按以下顺序运行：

1. 确认运行来源是 private 仓库，并确认输入的格式。
2. 确认账户级应用和两种登录方式（Cloudflare 和 One-time PIN）存在。如果不存在，不部署并停止。
3. 如果同名的 Worker 属于其他仓库，不部署并停止。
4. 指定了 `d1_database` 时，按名称查找 D1 数据库，不存在则创建。如果有 `migrations` 目录，就应用其中的迁移。
5. 生成 wrangler 配置并部署。不使用网站仓库的 wrangler 配置，并关闭 preview URL。
6. 创建或更新 Worker 级应用，写入后重新读取，确认与配置一致。如果应用已经与配置一致，则不写入任何内容。

## 账户的首次准备

每个 Cloudflare 账户只需一次，把账户设置为以下状态。这里不介绍在控制台中的操作方法，请参阅 Cloudflare 的文档。

`scripts/new-site.sh` 在部署前会使用第 5 步的令牌，通过 API 确认第 2 到第 4 项是否存在。如果有缺少的项，它不会向 GitHub 写入任何内容并停止。它不检查各项的内容，例如允许哪些人。

### 1. 启用 Zero Trust

Access 是 Zero Trust 的功能，所以要在账户中启用 Zero Trust。Free 计划就足够（最多 50 个用户）。即使是 Free 计划，申请时也需要登记付款方式。

### 2. 拥有 workers.dev 子域名

网站的 URL 为 `https://<Worker 名>.<子域名>.workers.dev`。

### 3. 用 Access 保护所有 Worker

准备一个以账户中所有 Worker 为对象的 Access 应用，只允许 Cloudflare 账户的成员。对象中要包含正式环境的 URL。如果应用只以预览 URL 为对象，action 不部署并停止。

有了这个应用，新的 Worker 从创建之时起就受到保护。action 创建 Worker 级应用，并把允许的邮箱地址加到其中。

### 4. 准备两种登录方式

在 Access 的登录方式（identity provider）中添加以下两种：

- Cloudflare。设置为只有账户成员才能登录。
- One-time PIN。使用发送到邮箱的 PIN 登录。

### 5. 创建 API 令牌

创建 Custom token，并赋予以下权限：

| 类型 | 权限 |
|---|---|
| Account | Workers Scripts: Edit |
| Account | Access: Apps and Policies: Edit |
| Account | Access: Organizations, Identity Providers, and Groups: Read |
| Account | D1: Edit |

只有当有网站指定 `d1_database` 时才需要 D1: Edit。令牌可使用的账户只限部署目标账户。

每个账户创建一个令牌就够了。在所有网站仓库中登记同一个令牌。

有了这个令牌，就能更改账户中所有 Worker 和 Access 的设置。赋予 D1: Edit 时，还能更改所有 D1 数据库。能写入网站仓库的人可以通过 workflow 使用该令牌，所以只把写入权限交给可信任的人。只想让某人查看网站时，把他添加到 `allowed-emails.txt`。

### 6. 把令牌保存到钥匙串（macOS）

`scripts/new-site.sh` 从钥匙串读取令牌。复制令牌后，运行以下命令：

```sh
security add-generic-password -U -a "$USER" -s cloudflare-workers-site-deploy -w "$(pbpaste)"
```

重新创建令牌时，也用同样的命令重新保存。之后对每个网站仓库运行 `scripts/new-site.sh`，secret 就会换成新的令牌。

## 在网站仓库中使用

运行一次 `scripts/new-site.sh`，即可完成从创建网站仓库到部署的全部步骤。假定在 macOS 上使用。

需要 `gh`、`git` 和 `jq`。请先用 `gh auth login` 登录 GitHub。

不需要 clone 本仓库。进入要放置网站仓库的目录，直接运行 GitHub 上的脚本，并传入网站仓库的名称：

```sh
cd ~/src
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/new-site.sh) my-site
```

每次运行都使用本仓库 `main` 上的脚本和 `templates` 中的文件。

脚本按以下顺序运行：

1. 确认账户的首次准备已完成。如果未完成，不向 GitHub 写入任何内容并停止。
2. 如果 private 仓库 `<owner>/my-site` 不存在，就创建它。owner 是用 gh 登录的 GitHub 用户。如果存在同名的 public 仓库，则停止。
3. 登记 secret `CLOUDFLARE_API_TOKEN` 和 variable `CLOUDFLARE_ACCOUNT_ID`。
4. 如果网站仓库是空的，就 clone 到 `./my-site`，放入 [`templates/deploy.yml`](templates/deploy.yml)、空的 `allowed-emails.txt` 和临时页面 `public/index.html`，然后 push 到 `main`。如果 `./my-site` 已存在且不是该网站仓库的 clone，则停止。如果网站仓库中已有文件，则不动这些文件，直接运行 workflow。
5. 等待部署完成，并显示网站的 URL。部署失败时，显示 workflow 运行结果的 URL 并停止。

中途停止时，再次运行同一条命令。已存在的内容不会重新创建，只创建缺少的部分。

刚创建的网站只有 Cloudflare 账户的成员可以查看。要让其他人也能查看，请按照[更改可以查看网站的人](#更改可以查看网站的人)，把邮箱地址写入 `allowed-emails.txt` 并 push。

此外还可以：

- 在 Organization 中创建网站仓库时，像 `my-org/my-site` 这样加上 owner。
- 不使用钥匙串时，把令牌放入环境变量 `CLOUDFLARE_API_TOKEN`。
- 令牌可以使用多个账户时，把部署目标的账户 ID 放入环境变量 `CLOUDFLARE_ACCOUNT_ID`。

更新网站时，push 到网站仓库的 `main`。需要构建的网站，在 `.github/workflows/deploy.yml` 中的 `actions/checkout` 和本 action 之间构建，并把输出目录指定为 `assets_dir`。

### 更改可以查看网站的人

在网站仓库根目录的 `allowed-emails.txt` 中，每行写一个可以用 PIN 查看的邮箱地址。以 `#` 开头的行和空行会被跳过。

```text
# 家人
alice@example.com
bob@example.com
```

修改文件并 push 到 `main` 后，该次部署会更新 Access。从文件中删除了邮箱地址的人将无法登录。已经登录的人在会话结束前（最长 24 小时）可能仍能查看。

如果 `allowed-emails.txt` 位于 `assets_dir` 中，它会作为网站的一部分被公开，因此 action 不部署并停止。`assets_dir: .` 时，请把要部署的文件移到其他目录。

### 使用 Worker 脚本和 D1 数据库

网站只靠静态文件不够时，把 Worker 脚本（如 `src/index.ts`）指定为 `main`。路径与 `assets_dir` 中的文件一致的请求，不运行脚本，直接返回该文件。其他请求会运行脚本，脚本也可以通过 `env.ASSETS` 返回静态文件。

要保存数据时，再把数据库名称指定为 `d1_database`。脚本通过 `env.DB` 使用数据库。数据库不存在时，action 会创建它。把 SQL 迁移文件放在网站仓库根目录的 `migrations` 目录中，action 每次部署前会先用 `wrangler d1 migrations apply` 应用尚未应用的迁移。迁移失败时，不部署并停止。

```yaml
      - uses: pencilrocketman/cloudflare-workers-site-deploy@v1
        with:
          cloudflare_api_token: ${{ secrets.CLOUDFLARE_API_TOKEN }}
          cloudflare_account_id: ${{ vars.CLOUDFLARE_ACCOUNT_ID }}
          main: src/index.ts
          d1_database: my-site
```

如果 `main` 或 `migrations` 位于 `assets_dir` 中，它们会作为网站的一部分被公开，因此 action 不部署并停止。

### inputs

| 名称 | 必需 | 默认值 | 说明 |
|---|---|---|---|
| `cloudflare_api_token` | ○ | | Cloudflare 的 API 令牌 |
| `cloudflare_account_id` | ○ | | Cloudflare 的账户 ID |
| `assets_dir` | | `public` | 要部署的目录，写相对于 workspace 的路径 |
| `worker_name` | | 仓库名 | Worker 名。转为小写，字母、数字和连字符以外的字符替换为连字符 |
| `main` | | 无 | Worker 脚本，写相对于 workspace 的路径。必须位于 `assets_dir` 之外 |
| `d1_database` | | 无 | 以 `env.DB` 绑定的 D1 数据库名称，使用小写字母、数字、`_` 和 `-`。需要同时指定 `main` |

### outputs

| 名称 | 说明 |
|---|---|
| `worker_name` | 已部署的 Worker 的名称 |
| `url` | 网站的 URL |

## 删除网站

把 Worker 名传给 `scripts/delete-site.sh` 并运行，即可从 Cloudflare 删除该 Worker 和 Worker 级应用。如果没有指定 `worker_name`，Worker 名就是网站仓库的名称。

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/pencilrocketman/cloudflare-workers-site-deploy/main/scripts/delete-site.sh) my-site
```

显示要删除的内容后，会要求输入 Worker 名。只有输入相同的名称时才删除。要跳过确认，加上 `--yes`。令牌和账户 ID 从与 `scripts/new-site.sh` 相同的地方读取。

不会动网站仓库。网站仓库还在时，下一次 push 会再次部署网站。要停止部署，运行脚本显示的 `gh workflow disable deploy.yml --repo <owner>/my-site`，或删除网站仓库。

即使已在控制台中先删除了 Worker，脚本也会根据应用名称找到应用并删除。如果什么都没有剩下，则什么也不做。

`scripts/delete-site.sh` 不会删除 D1 数据库，数据会保留。不再需要时，请在 Cloudflare 控制台中删除。

## 注意事项

- Worker 级应用的名称是 `<Worker 名> (<owner>/<repo>)`。action 根据括号中的仓库名识别应用的所有者，不会部署到由其他仓库的应用保护的 Worker。
- 在指定了 `worker_name` 的情况下更改仓库名，应用名括号中仍是旧名称，因此部署会停止。请在 Cloudflare 控制台中把应用名括号中的内容改为新的仓库名，或删除应用后再运行。如果没有指定 `worker_name`，会另外创建一个新名称的 Worker，旧的 Worker 和应用会保留。
- Worker 级应用由 action 管理。即使在控制台中更改，下一次部署时也会恢复原状。
- 同一个 Worker 有两个以上的 Worker 级应用时，部署会停止。请只保留一个，删除其余的。
- 指定了相同 `d1_database` 的网站共用同一个数据库。请为每个网站使用不同的名称。
- `assets_dir: .` 会部署整个仓库。要排除 `.github` 等，请在该目录中放置 `.assetsignore`。

## 版本

请用 `@v1` 这样的主版本标签引用。不兼容的更改会提升主版本后发布。
