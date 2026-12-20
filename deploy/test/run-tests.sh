#!/usr/bin/env bash
# Tests the deploy scripts against a pretend AWS account, AWS CDK, GitHub CLI and Cloudflare
# (test/fake-*). Nothing reaches AWS, GitHub or Cloudflare.
#   bash deploy/test/run-tests.sh
# Needs bash, jq, python3, Node.js and zip; runs shellcheck too if it's installed.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS="$(cd "$HERE/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The scripts work on a scratch copy of the repository's layout, so the real one isn't touched.
export DEPLOY_REPO_ROOT="$WORK/repo"
for dir in backend infra; do
  mkdir -p "$DEPLOY_REPO_ROOT/$dir"
  echo '{}' > "$DEPLOY_REPO_ROOT/$dir/package-lock.json"
done
cp -R "$SCRIPTS/../web" "$DEPLOY_REPO_ROOT/web"

export AWS_BIN="$HERE/fake-aws" FAKE_AWS_STATE="$WORK/state.json" FAKE_AWS_LOG="$WORK/calls.log"
export GH_BIN="$HERE/fake-gh" FAKE_GH_LOG="$WORK/gh.log"
export NPX_BIN="$HERE/fake-npx" FAKE_NPX_LOG="$WORK/npx.log"
export NPM_BIN="$HERE/fake-npm" FAKE_NPM_LOG="$WORK/npm.log"
export CURL_BIN="$HERE/fake-curl" FAKE_CURL_LOG="$WORK/curl.log" FAKE_CF_STATE="$WORK/cloudflare.json"
export CLOUDFLARE_API_TOKEN="" WAIT_SECONDS=0 AWS_SETTINGS="$WORK/none.env"
unset EXPECTED_ACCOUNT DOMAIN REGION
: > "$AWS_SETTINGS"
touch "$FAKE_AWS_LOG" "$FAKE_GH_LOG" "$FAKE_NPX_LOG" "$FAKE_NPM_LOG" "$FAKE_CURL_LOG"
chmod +x "$HERE"/fake-*

SITE=ChatRoom-Site CHAT=ChatRoom-Chat GH_STACK=ChatRoom-GitHubDeploy
SOCKET=wss://abc123.execute-api.ap-southeast-2.amazonaws.com/live
TEST_DOMAIN=chat.nikhilamin.com   # only for these tests; the real default is none

passed=0
pass() { passed=$((passed + 1)); printf '  ok  %s\n' "$*"; }
fail() { printf '  FAIL %s\n' "$*" >&2; exit 1; }
state() { jq -r "$1" "$FAKE_AWS_STATE"; }
lines() { wc -l < "$1" | tr -d ' '; }
since() { tail -n +"$(($2 + 1))" "$1"; }
writes_since() { since "$FAKE_AWS_LOG" "$1" \
  | grep -cE '"(create|put|attach|delete|detach|start|update|add|remove|tag)-' || true; }
cdk_since() { since "$FAKE_NPX_LOG" "$1" | jq -r 'select(.args[0] == "cdk") | .args[1:] | join(" ")'; }
run() { "$@" > "$WORK/out.txt" 2>&1 </dev/null || { cat "$WORK/out.txt" >&2; fail "$* exited with an error"; }; }
run_fails() { if "$@" > "$WORK/out.txt" 2>&1 </dev/null; then cat "$WORK/out.txt" >&2; fail "$* should have stopped"; fi; }
said() { grep -q -- "$1" "$WORK/out.txt" || { cat "$WORK/out.txt" >&2; fail "expected output: $1"; }; }

echo "shellcheck"
if command -v shellcheck >/dev/null; then
  (cd "$SCRIPTS" && shellcheck -x -s bash --severity=warning ./*.sh test/run-tests.sh) \
    || fail "shellcheck found problems"
  pass "no warnings"
else
  echo "  (skipped, shellcheck isn't installed)"
fi

echo "setup.sh on an empty account, with no address"
run "$SCRIPTS/setup.sh" --dry-run
[[ "$(writes_since 0)" == 0 ]] || fail "dry run sent a write call"
[[ ! -s "$FAKE_GH_LOG" ]] || fail "dry run called GitHub"
! cdk_since 0 | grep -qE '^(deploy|bootstrap)' || fail "dry run ran cdk deploy or bootstrap"
! grep -q uploaded "$FAKE_CURL_LOG" || fail "dry run uploaded the page"
said "\[dry run\] cdk bootstrap aws://123456789012/ap-southeast-2"
said "\[dry run\] cdk deploy $SITE $CHAT"
pass "--dry-run changes nothing and shows what it would make"

before_npx="$(lines "$FAKE_NPX_LOG")"
run "$SCRIPTS/setup.sh" --yes
[[ "$(cdk_since "$before_npx")" == "$(printf '%s\n' \
  'bootstrap aws://123456789012/ap-southeast-2 --tags app=chat-room' \
  "deploy $GH_STACK --exclusively --require-approval never --progress events" \
  "deploy $SITE $CHAT --exclusively --require-approval never --progress events")" ]] \
  || fail "unexpected cdk calls: $(cdk_since "$before_npx")"
since "$FAKE_NPX_LOG" "$before_npx" | jq -e 'select(.args[0] == "cdk" and .args[1] == "deploy")
  | select(.env.SITE_DOMAIN == "" and .env.GITHUB_OIDC_PROVIDER_EXISTS == "false"
           and .env.AWS_ACCESS_KEY_ID == "ASIAFAKE" and .env.AWS_SESSION_TOKEN == "fake-session-token"
           and .env.CDK_DEFAULT_ACCOUNT == "123456789012" and .env.GITHUB_REPO == "nikhil-amin/Chat-Room")' >/dev/null \
  || fail "the CDK didn't get the settings and the AWS CLI's credentials"
pass "bootstraps the CDK, then deploys the GitHub role, the page and the chat with the settings"
jq -e 'select(type == "object" and .uploaded) | select(.files | index("index.html") and index("app.js") and index("config.js") and index("notification.mp3"))' \
  "$FAKE_CURL_LOG" >/dev/null || fail "the web folder wasn't uploaded whole"
grep -qF "socketUrl: \"$SOCKET\"" "$FAKE_CURL_LOG.config.js" || fail "config.js doesn't point at the chat: $(cat "$FAKE_CURL_LOG.config.js")"
grep -qF 'socketUrl: null' "$SCRIPTS/../web/config.js" || fail "deploy changed the repository's own config.js"
! grep -q 'X-Amz-Signature' <(jq -c 'select(type == "array")' "$FAKE_CURL_LOG") || fail "the signed upload address was on curl's command line"
app_id="$(state ".stacks[\"$SITE\"].outputs.AppId")"
[[ "$(state ".apps[\"$app_id\"].jobs[-1].status")" == SUCCEED ]] || fail "the Amplify deploy didn't finish"
grep -q "main.$app_id.amplifyapp.com/config.js" "$FAKE_CURL_LOG" || fail "didn't check the page points at the chat"
pass "uploads the page with config.js pointing at the chat, and checks it answers"
[[ "$(state '[.apps[].domains | length] | add')" == 0 ]] || fail "added a domain with no DOMAIN set"
for var in "AWS_DEPLOY_ROLE_ARN arn:aws:iam::123456789012:role/chat-room-github-deploy" \
           "AWS_REGION ap-southeast-2" "SITE_DOMAIN none"; do
  jq -e --arg n "${var%% *}" --arg v "${var#* }" 'select(.args[:3] == ["variable", "set", $n] and .args[4] == $v)' \
    "$FAKE_GH_LOG" >/dev/null || fail "GitHub variable ${var%% *} not set"
done
! jq -e 'select(.args[0] == "secret")' "$FAKE_GH_LOG" >/dev/null || fail "set a GitHub secret"
pass "with no address, adds none, and sets the three GitHub variables (SITE_DOMAIN=none) and no secrets"

echo "setup.sh again, with an address"
before_npx="$(lines "$FAKE_NPX_LOG")"; : > "$FAKE_GH_LOG"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/setup.sh" --yes
! cdk_since "$before_npx" | grep -q '^bootstrap' || fail "bootstrapped again"
since "$FAKE_NPX_LOG" "$before_npx" | jq -e --arg d "$TEST_DOMAIN" 'select(.args[1] == "deploy" and .env.SITE_DOMAIN == $d)' >/dev/null \
  || fail "the CDK didn't get the address (it allows it as an origin)"
[[ "$(state ".apps[\"$app_id\"].domains[\"nikhilamin.com\"].subDomains[0].subDomainSetting.prefix")" == chat ]] \
  || fail "no $TEST_DOMAIN on Amplify"
said "_abc123.$TEST_DOMAIN  ->  _xyz789.acm-validations.aws"
said "$TEST_DOMAIN  ->  d111abc.cloudfront.net"
jq -e --arg d "$TEST_DOMAIN" 'select(.args[:3] == ["variable", "set", "SITE_DOMAIN"] and .args[4] == $d)' "$FAKE_GH_LOG" >/dev/null \
  || fail "SITE_DOMAIN not set in GitHub"
pass "keeps the bootstrap, adds the address to Amplify and prints its DNS records without a Cloudflare token"

export CLOUDFLARE_API_TOKEN="cf-test-token-123"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/setup.sh" --yes
[[ "$(jq -r '[.[] | select(.type == "CNAME" and .proxied == false) | .name] | sort | join(",")' "$WORK/cloudflare.json")" \
  == "_abc123.$TEST_DOMAIN,$TEST_DOMAIN" ]] || fail "the CNAME records aren't in Cloudflare as DNS only"
! grep -q cf-test-token-123 "$FAKE_CURL_LOG" || fail "the Cloudflare token was on curl's command line"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/setup.sh" --yes
said "$TEST_DOMAIN already points at d111abc.cloudfront.net"
[[ "$(jq length "$WORK/cloudflare.json")" == 2 ]] || fail "made duplicate DNS records"
pass "with a Cloudflare token, adds both records as DNS only, once, without the token on a command line"

echo "deploy.sh"
before_npx="$(lines "$FAKE_NPX_LOG")"
run "$SCRIPTS/deploy.sh" --site-only --yes --skip-install
[[ "$(cdk_since "$before_npx")" == "deploy $SITE --exclusively --require-approval never --progress events" ]] \
  || fail "--site-only deployed the chat: $(cdk_since "$before_npx")"
pass "--site-only leaves the chat alone"
FAKE_AMPLIFY_RESULT=FAILED run_fails "$SCRIPTS/deploy.sh" --yes --skip-install
said "Amplify didn't publish the page"
FAKE_CURL_DOWN=1 run_fails "$SCRIPTS/deploy.sh" --yes --skip-install
said "doesn't answer"
pass "fails when Amplify doesn't publish or the page doesn't answer"
before="$(lines "$FAKE_AWS_LOG")"
run "$SCRIPTS/deploy.sh" --dry-run --skip-install
[[ "$(writes_since "$before")" == 0 ]] || fail "deploy --dry-run sent a write call"
pass "deploy --dry-run changes nothing"
grep -q -- 'deploy/deploy.sh --yes --no-github' "$SCRIPTS/../.github/workflows/deploy.yml" \
  || fail "the Deploy workflow doesn't run deploy.sh"
pass "the Deploy workflow runs deploy.sh"

echo "status.sh"
before="$(lines "$FAKE_AWS_LOG")"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/status.sh"
[[ "$(writes_since "$before")" == 0 ]] || fail "status changed something"
said "$CHAT: UPDATE_COMPLETE"; said "WebSocket address: $SOCKET"; said "Messages kept"; said "Last deploy: "
said "https://$TEST_DOMAIN: PENDING_VERIFICATION"
grep -qx '  Through arn:aws:iam::123456789012:role/chat-room-github-deploy' "$WORK/out.txt" \
  || { cat "$WORK/out.txt" >&2; fail "the GitHub deploy role isn't printed once on its own line"; }
pass "shows the stacks, the chat, the page, its address and the deploy role once, and changes nothing"

echo "teardown.sh"
before="$(lines "$FAKE_AWS_LOG")"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/teardown.sh" --dry-run
[[ "$(writes_since "$before")" == 0 ]] || fail "teardown --dry-run sent a write call"
pass "--dry-run changes nothing"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/teardown.sh" --yes
[[ "$(state "[.stacks | has(\"$CHAT\", \"$SITE\")] | any")" == false ]] || fail "the chat or page is still there"
[[ "$(state '.apps | length')" == 0 ]] || fail "the Amplify app is still there"
[[ "$(jq length "$WORK/cloudflare.json")" == 0 ]] || fail "the DNS records are still in Cloudflare"
jq -e 'select(.args[:3] == ["variable", "delete", "AWS_DEPLOY_ROLE_ARN"])' "$FAKE_GH_LOG" >/dev/null || fail "didn't stop deploys"
[[ "$(state '.tables | length')" == 0 ]] || fail "a table is left: $(state '.tables')"
[[ "$(state ".stacks | has(\"$GH_STACK\")")" == true ]] || fail "deleted the GitHub role"
pass "takes the chat and page offline with the messages, deletes the DNS records, stops deploys, keeps the role"

DOMAIN=$TEST_DOMAIN run "$SCRIPTS/setup.sh" --yes
new_app="$(state ".stacks[\"$SITE\"].outputs.AppId")"
[[ -n "$new_app" && "$new_app" != "$app_id" && "$(state ".apps[\"$new_app\"].jobs[-1].status")" == SUCCEED ]] \
  || fail "setup didn't bring the page back"
[[ "$(jq length "$WORK/cloudflare.json")" == 2 ]] || fail "setup didn't put the DNS records back"
pass "setup.sh brings it back, with the address and DNS records"

printf 'no\n' | DOMAIN=$TEST_DOMAIN "$SCRIPTS/teardown.sh" --everything --yes > "$WORK/out.txt" 2>&1 || { cat "$WORK/out.txt"; fail "teardown --everything failed"; }
[[ "$(state '.stacks | has("CDKToolkit")')" == true ]] || fail "deleted the bootstrap without the typed word"
pass "--everything keeps the bootstrap unless its name is typed"
DOMAIN=$TEST_DOMAIN run "$SCRIPTS/setup.sh" --yes
printf 'CDKToolkit\n' | DOMAIN=$TEST_DOMAIN "$SCRIPTS/teardown.sh" --everything --yes > "$WORK/out.txt" 2>&1 || { cat "$WORK/out.txt"; fail "teardown --everything failed"; }
[[ "$(state '.stacks | length')" == 0 && "$(state '.tables | length')" == 0 && "$(state '.buckets | length')" == 0 \
   && "$(state '.oidc | length')" == 0 ]] || { cat "$WORK/out.txt"; fail "something is left: $(cat "$FAKE_AWS_STATE")"; }
pass "--everything with the typed name removes every stack, the tables and the CDK bucket"

echo "settings"
rm -f "$FAKE_AWS_STATE" "$WORK/cloudflare.json"
printf 'DOMAIN=none\nREGION=$(touch %s/ran)\n' "$WORK" > "$WORK/settings.env"
AWS_SETTINGS="$WORK/settings.env" run "$SCRIPTS/status.sh"
[[ ! -e "$WORK/ran" ]] || fail "a settings file ran a command"
said 'Region: $(touch'
pass "a settings file is read, never run"
EXPECTED_ACCOUNT=999999999999 run_fails "$SCRIPTS/status.sh"
said "but EXPECTED_ACCOUNT is 999999999999"
pass "stops when signed in to another account than EXPECTED_ACCOUNT"

rm -f "$FAKE_AWS_STATE"
echo '{"oidc": ["arn:aws:iam::123456789012:oidc-provider/token.actions.githubusercontent.com"]}' > "$FAKE_AWS_STATE"
before_npx="$(lines "$FAKE_NPX_LOG")"
run "$SCRIPTS/setup.sh" --yes --no-github
since "$FAKE_NPX_LOG" "$before_npx" | jq -e --arg s "$GH_STACK" 'select(.args[1] == "deploy" and (.args | index($s)) and .env.GITHUB_OIDC_PROVIDER_EXISTS == "true")' >/dev/null \
  || fail "didn't reuse the GitHub sign-in provider that was already there"
said "AWS_DEPLOY_ROLE_ARN   arn:aws:iam::123456789012:role/chat-room-github-deploy"
pass "reuses an existing GitHub sign-in provider; --no-github prints the variables instead"

echo
echo "All $passed checks passed."
