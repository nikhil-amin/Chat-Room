# Deploying Chat-Room to AWS

Everything to do with the live chat is in this folder, and this page is the one guide for it. The
whole setup is made by one command, `./setup.sh`, and every script asks before anything that changes
permissions or deletes data.

```
browser ──https──▶ AWS Amplify Hosting          the page (web/), with config.js pointing at the chat
   │
   └──wss (WebSocket)──▶ API Gateway WebSocket API   keeps every open page connected
                              │  $connect / $disconnect / every message
                              ▼
                          AWS Lambda (Node.js 22)     backend/src/lambda.ts
                              │
                              ├──▶ DynamoDB  Connections   who is online right now
                              └──▶ DynamoDB  Messages      deleted after 30 days (TTL)

GitHub Actions: CI passes on master ─▶ Deploy signs in to AWS with OIDC (no stored keys)
                                   ─▶ cdk deploy (page and chat) ─▶ upload web/ to Amplify
```

Everything on AWS is made by the AWS CDK (the code is in `infra/`). The scripts here run the CDK for
you, so you don't need to learn it. There are no secrets to set up: there is no database password and
no sign-in key.

| What | Service | Cost at this size |
| --- | --- | --- |
| The page, its certificate and CDN | AWS Amplify Hosting, Basic plan | $0 on the free Basic plan |
| Open connections and messages | API Gateway WebSocket API | $0 for 1 million messages and 750,000 connection minutes a month in a new account's first 12 months; then about $1 per million messages and $0.25 per million minutes (US prices, Sydney is a little higher) |
| Handling each message | AWS Lambda | $0 inside the 1 million requests a month free tier |
| Connections and messages | DynamoDB on-demand | $0 at this size (25 GB of storage is free) |
| Logs, kept 2 weeks | CloudWatch Logs | a few cents at most |

A small chat should cost close to nothing. Each message counts once when it's sent and once for each
person it's delivered to, so 10 people chatting all evening is still only a few thousand messages.
`./status.sh` prints a rough figure any time.

## What keeps the bill and the room safe

- **Per-person limit:** each open page can send 5 messages every 10 seconds; more get "Slow down".
- **Overall limit:** API Gateway turns away traffic above 20 messages a second (bursts of 50), so a
  flood can't run up the bill.
- **Size limits:** names up to 30 characters, messages up to 1,000.
- **Only this page:** the chat refuses browsers on any other website (it checks the page's address).
- **Nothing runs as code:** messages are shown as plain text, so `<script>` is just text.
- **Messages expire:** DynamoDB deletes them 30 days after they're sent.

Anyone with the link can post under any name, as in the 2018 version. If spam becomes a problem,
the next step is a sign-in (for example with Google).

## What you install first

The scripts are bash scripts. On Windows they don't run in Command Prompt or PowerShell, so use
**WSL** (Windows Subsystem for Linux). A Mac or Linux terminal works as it is. AWS CloudShell also
works.

1. **WSL with Ubuntu** (Windows only). In PowerShell as administrator: `wsl --install -d Ubuntu`,
   restart, and finish Ubuntu's first-run setup. Open the **Ubuntu** terminal for everything below.
2. **`jq`, `zip`, `curl` and `git`:** `sudo apt update && sudo apt install -y jq zip unzip curl git`
   (on a Mac: `brew install jq`).
3. **Node.js 22**, with nvm: `nvm install 22`.
4. **The AWS CLI v2.**
5. **The GitHub CLI (`gh`)**, so the scripts can set the deploy settings for you, then
   `gh auth login`. It's optional; without it the scripts print what to set by hand.

If you set up Notes-By-Nerds from the same computer, all of this is already there.

## Set it up

1. **Make an AWS project for it** (AWS Settings > Projects > Create project, named `chat-room`), so it
   stays apart from your other apps. Then sign in to it:

   ```bash
   aws login
   ```

   Check you're in the right one with `aws sts get-caller-identity`. To make the scripts refuse any
   other account, put its ID in `EXPECTED_ACCOUNT` in `settings.env` (see "Settings" below).

2. **Get the code** (in WSL, in your Linux home folder, not under `/mnt/c`).

   ```bash
   git clone https://github.com/nikhil-amin/Chat-Room.git
   cd Chat-Room/deploy
   ```

3. **See what it would do, then do it.**

   ```bash
   ./setup.sh --dry-run
   ./setup.sh
   ```

That's the whole setup. `setup.sh` makes whatever is missing, in this order, and leaves what's already
there alone, so it's safe to run again at any time:

1. **The AWS CDK bootstrap** (a stack called `CDKToolkit`), once per account and Region.
2. **A role for GitHub Actions** (`ChatRoom-GitHubDeploy`). GitHub signs in with OIDC, so no AWS keys
   are stored in GitHub, and only the `master` branch of this repository can use it.
3. **The page and the chat** (`ChatRoom-Site`, `ChatRoom-Chat`), then the first deploy: it bundles
   the Lambda function, writes the chat's WebSocket address into `config.js`, uploads `web/` to
   Amplify, and checks the page answers.
4. **The page's own address**, if you set `DOMAIN` (see below). Without it the page lives at the
   `amplifyapp.com` address that `setup.sh` prints at the end.
5. **DNS** on Cloudflare for that address, if you set one.
6. **GitHub deploy settings** (`AWS_DEPLOY_ROLE_ARN`, `AWS_REGION`, `SITE_DOMAIN` as repository
   variables), so every merge deploys.

Open the address it prints, type a name and send a message. Open it in a second window (or on your
phone) to see messages arrive instantly.

## Giving it your own address

By default the page uses only its `amplifyapp.com` address. To use an address under your domain, put
it in `settings.env` (or pass it for one run) and run setup again:

```bash
cp settings.example.env settings.env     # once; settings.env is git-ignored
# edit settings.env: DOMAIN=chat.example.com and DNS_ZONE=example.com
./setup.sh
```

Amplify needs two `CNAME` records: one that proves you own the name (for the certificate) and one that
points the name at the page. `setup.sh` prints both. In Cloudflare, open your domain > **DNS > Records
> Add record**, and add each one with **Proxy status: DNS only** (the grey cloud). A proxied (orange)
record stops the certificate from being issued.

To have the script add them, make a token in Cloudflare under **My Profile > API Tokens > Create
Token > Edit zone DNS**, limited to that one zone, and run:

```bash
read -rs CLOUDFLARE_API_TOKEN && export CLOUDFLARE_API_TOKEN   # paste the token, press Enter
./setup.sh
```

The certificate usually takes a few minutes. `./status.sh` shows how it's going. Delete the
Cloudflare token afterwards if you made one only for this.

## How a release reaches the site

1. A pull request runs **CI**: the backend tests, the CDK tests and the deploy script tests.
2. After CI passes on `master`, **Deploy** signs in to AWS with the GitHub role and runs
   `deploy/deploy.sh`: the chat first, then the page.
3. It checks the page answers and points at the chat.

If a release fails, the Deploy run fails and GitHub emails you. Fix it and merge again, or start the
Deploy workflow by hand from the Actions tab. Deploy skips quietly until `AWS_DEPLOY_ROLE_ARN` is set,
so merges before the first `setup.sh` don't fail.

You can also deploy from your own computer any time: `./deploy.sh` (or `./deploy.sh --site-only` for
a page-only change).

## Take it offline, and bring it back

```bash
./teardown.sh --dry-run
./teardown.sh
```

It deletes the chat (with its saved messages) and the page, removes the DNS records (or lists them for
you), and clears `AWS_DEPLOY_ROLE_ARN` in GitHub so deploys skip. To bring it back, run `./setup.sh`
again. It comes back empty, with a new `amplifyapp.com` address.

To remove everything instead, run `./teardown.sh --everything`. It takes it offline first, then asks
about the GitHub role and the CDK bootstrap. To delete the bootstrap you type `CDKToolkit`; anything
else keeps it (other CDK apps in the same account and Region use it too). The AWS project itself is
closed in AWS Settings > Projects.

## Other commands

| Command | What it does |
| --- | --- |
| `./status.sh` | Shows what exists right now, the chat's address, the certificate's state and a rough monthly cost. Changes nothing. |
| `./deploy.sh` | Puts the current code online. |
| `aws logs tail /chat-room/chat --follow` | Shows the chat's logs as they come in. |

Every script takes `--dry-run` (change nothing) and `--yes` (don't ask the yes/no questions; deleting
the CDK bootstrap still needs typing). `setup.sh` and `teardown.sh` take `--no-github` (don't use the
GitHub CLI even if it's signed in). `--help` lists the rest.

## Settings

The scripts need no settings file for the default setup: Sydney, no custom address, this repository.
To change any of that, copy `settings.example.env` to `settings.env` in this folder and edit it. The
file is read as plain settings, never run. An environment variable of the same name wins for one run,
for example `DOMAIN=none ./status.sh`.

## Notes on the Region

AWS puts new projects made from India in **Asia Pacific (Sydney)**, `ap-southeast-2`, on its free plan,
and the scripts default to it. Set `REGION` in `settings.env` if your project is somewhere else.

## Limits to know

- API Gateway closes a connection after 10 minutes with no traffic and after 2 hours in any case. The
  page pings every 8 minutes and reconnects by itself, so people don't notice.
- Sending a message reads the list of who's online and posts to each of them, which is right for a
  small room. A room with thousands of people at once would need a different design.

## What's in this folder

| Path | What it is |
| --- | --- |
| `setup.sh`, `deploy.sh`, `teardown.sh`, `status.sh` | The commands above |
| `lib.sh`, `settings.example.env` | Shared code and the names the scripts use |
| `test/` | Tests for the scripts, with a pretend AWS, npm, npx, curl and GitHub CLI |

The AWS setup itself is in `infra/` (AWS CDK in TypeScript), and the Lambda entry point is
`backend/src/lambda.ts`. The GitHub workflows are in `.github/workflows/`: `ci.yml` and `deploy.yml`.

## Testing the scripts

```bash
bash deploy/test/run-tests.sh
```

This runs every script against a pretend AWS account, pretend npm and CDK, a pretend Cloudflare and a
pretend GitHub CLI, so nothing real is touched. It checks that dry runs change nothing, that a second
setup creates nothing new, that the uploaded page points at the chat, that the Cloudflare token never
appears on a command line, and that teardown deletes only what it says. With `shellcheck` installed it
lints the scripts. Only you run the scripts against real AWS.

## Sources

- [Amazon API Gateway pricing](https://aws.amazon.com/api-gateway/pricing/) (WebSocket messages and connection minutes)
