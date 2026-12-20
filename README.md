# Chat-Room

[![CI](https://github.com/nikhil-amin/Chat-Room/actions/workflows/ci.yml/badge.svg)](https://github.com/nikhil-amin/Chat-Room/actions/workflows/ci.yml)

A small public chat room where messages show up for everyone instantly. Type a name and a message,
and everyone with the page open sees it at once, with a sound if they want one.

It started in 2018 as a PHP and MySQL app that checked for new messages every second. In 2026 it was
rebuilt to run serverless on AWS for close to nothing a month, with real-time WebSockets.

## Features

- **Instant messages** over WebSockets: no refreshing, no polling.
- **Last 50 messages** shown when you open the page; messages are deleted after 30 days.
- **Plain text only:** apostrophes, emoji and `<html>` all show exactly as typed and never run as code.
- **Spam limits:** 5 messages per 10 seconds per person, names up to 30 characters, messages up to 1,000.
- **Works on phones**, follows the device's light or dark setting, remembers your name, and can mute
  the notification sound.
- **Reconnects by itself** if the connection drops.

## How it works

```
web/       the page: plain HTML, CSS and JavaScript, no build step
backend/   the chat: one Lambda function (TypeScript) for every WebSocket event, plus a local dev server
infra/     the AWS setup in AWS CDK (TypeScript)
deploy/    one-command setup, deploy, status and teardown scripts, and the AWS guide
```

The page opens a WebSocket to an **API Gateway WebSocket API**. API Gateway keeps every connection
open and calls a **Lambda** function when someone connects, leaves or sends something. The function
saves the message in **DynamoDB** and pushes it to everyone connected. The page itself is static files
on **AWS Amplify Hosting**. Everything bills per use, so a quiet room costs nothing.

| Part | Built with |
| --- | --- |
| Page | HTML, CSS, JavaScript (no framework) |
| Chat | Node.js 22, TypeScript, AWS SDK v3 |
| Data | DynamoDB on-demand, with TTL |
| Hosting | API Gateway WebSocket API, AWS Lambda, AWS Amplify Hosting |
| Infrastructure | AWS CDK, GitHub Actions with OIDC (no stored AWS keys) |

## Run it on your computer

Needs Node.js 22 or later. No AWS account is needed: the dev server runs the same chat code with
messages kept in memory.

```bash
cd backend
npm install
npm run dev
```

Then open <http://localhost:8080> in two windows and chat between them.

## Tests

```bash
cd backend && npm test          # the chat's rules: limits, cleaning, history, broadcasting, DynamoDB calls
cd infra && npm test            # the AWS setup: routes, throttling, tables, permissions
bash deploy/test/run-tests.sh   # the deploy scripts, against a pretend AWS account
```

CI runs all three on every pull request.

## Put it on AWS

One command sets up everything in your own AWS account, and after that every merge to `master`
deploys by itself. [deploy/README.md](deploy/README.md) is the step-by-step guide, including the cost
and how to give it your own address.

## The 2018 version

The original was three PHP files and a MySQL table, built with PHP, MySQLi and AJAX that fetched every
message once a second.

<img src="docs/2018-version.png" width="600" alt="The 2018 Chat-Room">

Its code is in this repository's history before the 2026 rebuild.
