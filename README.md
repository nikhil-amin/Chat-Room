# <img src="web/logo.svg" width="36" alt=""> Chat-Room

[![CI](https://github.com/nikhil-amin/Chat-Room/actions/workflows/ci.yml/badge.svg)](https://github.com/nikhil-amin/Chat-Room/actions/workflows/ci.yml)
[![Deploy](https://github.com/nikhil-amin/Chat-Room/actions/workflows/deploy.yml/badge.svg)](https://github.com/nikhil-amin/Chat-Room/actions/workflows/deploy.yml)

A small public chat room where messages show up for everyone instantly. Type a name and a message,
and everyone with the page open sees it at once, with a sound if they want one.

**Live chat: [chatroom.nikhilamin.com](https://chatroom.nikhilamin.com)**

Built in 2018 as a PHP and MySQL app that checked for new messages every second, and rebuilt in 2026
as a serverless, real-time chat on AWS with WebSockets, tests, CI and automatic deploys. A quiet room
costs close to nothing to run.

## Features
* **Instant messages** over WebSockets: no refreshing and no polling.
* **Recent history:** the last 50 messages show when you open the page.
* **Plain text only:** apostrophes, emoji and `<html>` show exactly as typed and never run as code.
* **Spam limits:** 5 messages per 10 seconds per person, names up to 30 characters, messages up to 1,000.
* **Works on phones**, follows the device's light or dark setting, remembers your name, and lets you
  mute the notification sound.
* **Reconnects by itself** if the connection drops.
* **Messages expire:** they are deleted 30 days after they're sent.

## Tech stack
| Layer | Technology |
| --- | --- |
| Page | HTML, CSS and JavaScript, no framework and no build step |
| Chat | Node.js 22, TypeScript, AWS SDK v3 |
| Data | Amazon DynamoDB on-demand, with TTL to delete old messages |
| Hosting | AWS Amplify Hosting (page), Amazon API Gateway WebSocket API and AWS Lambda (chat) |
| Infrastructure as code | AWS CDK in TypeScript |
| CI/CD | GitHub Actions, deploying to AWS with OIDC (no stored AWS keys) |

## Architecture
```
browser ──https──▶ AWS Amplify Hosting              the page (web/)
   │
   └──wss (WebSocket)──▶ API Gateway WebSocket API   keeps every open page connected
                              │  $connect / $disconnect / every message
                              ▼
                          AWS Lambda (Node.js 22)     backend/src/lambda.ts
                              │
                              ├──▶ DynamoDB  Connections   who is online right now
                              └──▶ DynamoDB  Messages      deleted after 30 days (TTL)
```
API Gateway keeps every connection open and calls one Lambda function when someone connects, leaves
or sends something. The function saves the message in DynamoDB and pushes it to everyone connected.
The same chat code also runs in a local dev server with messages kept in memory, so you can try it
without an AWS account.

## Security
* Messages are drawn with `textContent`, never `innerHTML`, so nothing anyone types can run as code.
* Each person can send 5 messages every 10 seconds, and API Gateway turns away traffic above 20
  messages a second (bursts of 50), so a flood can't run up the bill.
* The chat accepts connections only from its own page (it checks the browser's `Origin`).
* There are no secrets to leak: no database password, no sign-in keys, and no AWS keys stored in GitHub.

There is no sign-in, so anyone with the link can post under any name, as in the 2018 version. If spam
becomes a problem, the next step is a sign-in.

## Project structure
```
web/       the page: plain HTML, CSS and JavaScript, plus the logo and icons
backend/   the chat: one Lambda function for every WebSocket event, a local dev server, and tests
infra/     the AWS setup in AWS CDK (TypeScript), and its tests
deploy/    setup, deploy, status and teardown scripts, and the deployment guide
docs/      the 2018 screenshot
```

## Getting started
You need Node.js 22 or newer. No AWS account is needed: the dev server runs the same chat code with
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
GitHub Actions runs all three on every pull request.

## Deployment
One command, `./setup.sh` in the `deploy` folder, builds the whole AWS setup with the CDK. After
that, every merge to `master` deploys automatically once CI passes: GitHub Actions signs in to AWS
with OIDC, deploys the chat and uploads the page to Amplify. The step-by-step guide, with the cost and
how to give it your own address, is [deploy/README.md](deploy/README.md).

## The 2018 version
The original was three PHP files and a MySQL table, built with PHP, MySQLi, Bootstrap 4 and AJAX that
fetched every message once a second.

<img src="docs/2018-version.png" width="600" alt="The 2018 Chat-Room">

Its code is in this repository's history before the 2026 rebuild.

## Contributing
Suggestions and bug reports are welcome. Please [open an issue](https://github.com/nikhil-amin/Chat-Room/issues),
or send a pull request against `master`.

## Author
**Nikhil Amin**, Java Full Stack Developer: [nikhilamin.com](https://nikhilamin.com) · [GitHub](https://github.com/nikhil-amin) · [LinkedIn](https://www.linkedin.com/in/nikhilamin073)
