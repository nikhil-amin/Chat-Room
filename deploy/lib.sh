# shellcheck shell=bash disable=SC2034  # the settings here are used by the scripts that source it
# Shared settings and helpers for the scripts in deploy/. Not meant to be run on its own.
#
# Every setting below can be changed in two ways:
#   - a settings file: copy settings.example.env to settings.env and edit it (or point AWS_SETTINGS
#     at another file). Use this when you set the app up in your own AWS account.
#   - an environment variable for one run, which wins over the file, for example:
#       DOMAIN=chat.example.com ./setup.sh --dry-run
# The AWS CLI's own settings work too, for example AWS_PROFILE=chat-room.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SETTING_NAMES=(APP REGION DOMAIN DNS_ZONE GITHUB_REPO GITHUB_BRANCH EXPECTED_ACCOUNT)

# Reads NAME=value lines for the names above. The file is read, never run, so it can't run commands.
load_settings() {
  local file="$1" line name value
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    [[ "$line" =~ ^[[:space:]]*([A-Z_]+)[[:space:]]*=[[:space:]]*(.*)$ ]] \
      || { printf 'Warning: skipped a line in %s: %s\n' "$file" "$line" >&2; continue; }
    name="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
    value="${value%%[[:space:]]#*}"; value="${value%"${value##*[![:space:]]}"}"
    value="${value#[\"\']}"; value="${value%[\"\']}"
    [[ "$value" == "~"* ]] && value="$HOME${value:1}"
    if [[ " ${SETTING_NAMES[*]} " != *" $name "* ]]; then
      printf 'Warning: %s in %s isn'"'"'t a setting these scripts use\n' "$name" "$file" >&2; continue
    fi
    [[ -n "${!name+set}" ]] || printf -v "$name" '%s' "$value"   # an environment variable wins
  done < "$file"
}
SETTINGS_FILE="${AWS_SETTINGS:-$SCRIPT_DIR/settings.env}"
[[ -n "${AWS_SETTINGS:-}" && ! -f "$AWS_SETTINGS" ]] && { echo "Error: AWS_SETTINGS file $AWS_SETTINGS not found" >&2; exit 1; }
load_settings "$SETTINGS_FILE"

APP="${APP:-chat-room}"                        # tag app=<this> goes on everything; names start with it
REGION="${REGION:-ap-southeast-2}"                  # your project's Region (Sydney)
DOMAIN="${DOMAIN-none}"                             # the site's address, like chat.example.com; "none" for only the amplifyapp.com one
[[ "$DOMAIN" == none ]] && DOMAIN=""
DNS_ZONE="${DNS_ZONE:-nikhilamin.com}"              # the Cloudflare zone that holds DOMAIN
GITHUB_REPO="${GITHUB_REPO:-nikhil-amin/Chat-Room}"
GITHUB_BRANCH="${GITHUB_BRANCH:-master}"            # merges to this branch are deployed

# The AWS CDK stacks in infra/ (their names are fixed in infra/bin/app.ts).
SITE_STACK="ChatRoom-Site"
CHAT_STACK="ChatRoom-Chat"
GITHUB_STACK="ChatRoom-GitHubDeploy"
SITE_BRANCH="main"                                  # the Amplify branch that serves the site
LOG_GROUP="/chat-room/chat"

REPO_ROOT="${DEPLOY_REPO_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"   # the tests point this at a copy

DRY_RUN=0
ASSUME_YES=0
NO_GITHUB=0
GITHUB=0                                            # 1 when the GitHub CLI is installed and signed in
GH_BIN="${GH_BIN:-gh}"
NPM_BIN="${NPM_BIN:-npm}"
NPX_BIN="${NPX_BIN:-npx}"
CURL_BIN="${CURL_BIN:-curl}"
ACCOUNT_ID=""

if [[ -t 1 ]]; then BOLD=$'\e[1m'; DIM=$'\e[2m'; RED=$'\e[31m'; GREEN=$'\e[32m'; RESET=$'\e[0m'
else BOLD=""; DIM=""; RED=""; GREEN=""; RESET=""; fi

say()  { printf '%s\n' "$*"; }
step() { printf '\n%s==> %s%s\n' "$BOLD" "$*" "$RESET"; }
ok()   { printf '    %s%s%s\n' "$GREEN" "$*" "$RESET"; }
note() { printf '    %s\n' "$*"; }
warn() { printf '%sWarning:%s %s\n' "$RED" "$RESET" "$*" >&2; }
die()  { printf '%sError:%s %s\n' "$RED" "$RESET" "$*" >&2; exit 1; }

# The AWS CLI, always in the project's Region and with JSON output.
awscli() { "${AWS_BIN:-aws}" --region "$REGION" --output json "$@"; }

# Read-only calls always run, so a dry run still shows what exists today.
aws_read() { awscli "$@"; }

# Calls that change something only print in a dry run (to stderr, so captured output stays clean).
aws_write() {
  if (( DRY_RUN )); then
    printf '    %s[dry run] aws %s%s\n' "$DIM" "$*" "$RESET" >&2
    return 0
  fi
  awscli "$@"
}

# True when a read call fails because the thing does not exist (other errors stop the script).
exists() {
  local err
  if err="$(awscli "$@" 2>&1 >/dev/null)"; then return 0; fi
  if grep -qE 'NotFound|NoSuchEntity|DoesNotExist|does not exist|404' <<<"$err"; then return 1; fi
  die "aws $* failed: $err"
}

# Ask a yes/no question. --yes answers yes for you; a dry run answers yes because nothing changes.
confirm() {
  (( ASSUME_YES || DRY_RUN )) && return 0
  local answer
  read -r -p "$1 [y/N] " answer
  [[ "$answer" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# For things that can't be undone: the person has to type the exact word. --yes does not skip this
# unless CONFIRM_DELETE is set to that same word, so a script can't delete data by accident.
confirm_typed() {
  local word="$1" prompt="$2" answer
  (( DRY_RUN )) && return 0
  if [[ "${CONFIRM_DELETE:-}" == "$word" ]]; then return 0; fi
  printf '%s%s%s\n' "$RED" "$prompt" "$RESET"
  read -r -p "Type ${word} to go ahead, anything else to skip: " answer
  [[ "$answer" == "$word" ]]
}

# Common flags. Scripts call this with their own arguments and get the rest back in REST_ARGS.
REST_ARGS=()
parse_common_flags() {
  REST_ARGS=()
  while (($#)); do
    case "$1" in
      --dry-run) DRY_RUN=1 ;;
      --yes|-y) ASSUME_YES=1 ;;
      --no-github) NO_GITHUB=1 ;;
      *) REST_ARGS+=("$1") ;;
    esac
    shift
  done
}

# Checks the tools and shows which AWS account the script is about to change ("quiet" skips the
# summary, for a script that another one runs).
preflight() {
  local quiet="${1:-}"
  command -v "${AWS_BIN:-aws}" >/dev/null || die "the AWS CLI isn't installed. See deploy/README.md."
  command -v jq >/dev/null || die "jq isn't installed. See deploy/README.md."
  local who
  who="$(awscli sts get-caller-identity 2>&1)" || die "the AWS CLI isn't signed in. Run: aws login   (details in deploy/README.md)
$who"
  ACCOUNT_ID="$(jq -r .Account <<<"$who")"
  if [[ -n "${EXPECTED_ACCOUNT:-}" && "$EXPECTED_ACCOUNT" != "$ACCOUNT_ID" ]]; then
    die "this is account $ACCOUNT_ID, but EXPECTED_ACCOUNT is $EXPECTED_ACCOUNT. Pick the $APP project in 'aws login'."
  fi
  if (( !NO_GITHUB )) && command -v "$GH_BIN" >/dev/null && "$GH_BIN" auth status >/dev/null 2>&1 </dev/null; then
    GITHUB=1
  fi
  [[ -n "$quiet" ]] && return 0
  [[ -f "$SETTINGS_FILE" ]] && say "${BOLD}Settings:${RESET} $SETTINGS_FILE"
  say "${BOLD}AWS account:${RESET} $ACCOUNT_ID   ${BOLD}Region:${RESET} $REGION   ${BOLD}Signed in as:${RESET} $(jq -r .Arn <<<"$who")"
  say "${BOLD}Site:${RESET} ${DOMAIN:-only its amplifyapp.com address}"
  if (( GITHUB )); then
    say "${BOLD}GitHub:${RESET} $GITHUB_REPO, through the GitHub CLI"
  else
    say "${BOLD}GitHub:${RESET} the GitHub CLI isn't signed in here, so GitHub settings are printed for you to add"
  fi
  (( DRY_RUN )) && say "${DIM}Dry run: nothing will be changed. Lines starting with [dry run] show what would happen.${RESET}"
  return 0
}

# Checks for Node.js 22 or later and npm, which the AWS CDK needs.
need_node() {
  command -v node >/dev/null && command -v "$NPM_BIN" >/dev/null \
    || die "Node.js 22 and npm aren't installed. See deploy/README.md."
  local major
  major="$(node -p 'process.versions.node.split(".")[0]')"
  (( major >= 22 )) || die "this is Node.js $major; the app needs 22 or later. See deploy/README.md."
}

# Installs a folder's packages exactly as its package-lock.json says, unless they're already there.
npm_install() {
  local dir="$REPO_ROOT/$1"
  if [[ -d "$dir/node_modules" && "$dir/node_modules/.package-lock.json" -nt "$dir/package-lock.json" ]]; then
    ok "$1: packages already installed"
    return 0
  fi
  (cd "$dir" && "$NPM_BIN" ci --no-audit --no-fund --loglevel=error >/dev/null)
  ok "$1: installed packages"
}

# Runs the AWS CDK from infra/ with this script's settings. The AWS CLI hands over its current
# credentials (so 'aws login' works for the CDK too); they go in the environment, not on a command line.
cdk() {
  local creds
  creds="$(awscli configure export-credentials --format process)" \
    || die "couldn't get credentials from the AWS CLI. Run: aws login"
  (
    AWS_ACCESS_KEY_ID="$(jq -r .AccessKeyId <<<"$creds")"
    AWS_SECRET_ACCESS_KEY="$(jq -r .SecretAccessKey <<<"$creds")"
    AWS_SESSION_TOKEN="$(jq -r '.SessionToken // empty' <<<"$creds")"
    export AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
    [[ -n "$AWS_SESSION_TOKEN" ]] || unset AWS_SESSION_TOKEN
    unset AWS_PROFILE
    export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION"
    export CDK_DEFAULT_ACCOUNT="$ACCOUNT_ID" CDK_DEFAULT_REGION="$REGION"
    export SITE_DOMAIN="$DOMAIN"
    export GITHUB_REPO GITHUB_BRANCH GITHUB_OIDC_PROVIDER_EXISTS="${GITHUB_OIDC_PROVIDER_EXISTS:-false}"
    cd "$REPO_ROOT/infra"
    "$NPX_BIN" --no-install cdk "$@"
  )
}

# A CloudFormation stack's status, or nothing when it doesn't exist.
stack_status() {
  exists cloudformation describe-stacks --stack-name "$1" || return 0
  aws_read cloudformation describe-stacks --stack-name "$1" | jq -r '.Stacks[0].StackStatus'
}

# One output of a stack, or nothing.
stack_output() {
  exists cloudformation describe-stacks --stack-name "$1" || return 0
  aws_read cloudformation describe-stacks --stack-name "$1" \
    | jq -r --arg k "$2" '.Stacks[0].Outputs // [] | map(select(.OutputKey == $k))[0].OutputValue // empty'
}

# Cloudflare's API, with the token sent from a file descriptor so it never shows in the process list.
cloudflare() {
  local path="$1"; shift
  "$CURL_BIN" -fsS -H @<(printf 'Authorization: Bearer %s\n' "$CLOUDFLARE_API_TOKEN") \
    -H 'Content-Type: application/json' "$@" "https://api.cloudflare.com/client/v4/$path"
}

# Waits until a read call's output (through a jq filter) is one of the wanted values (|-separated).
wait_for() {
  local what="$1" filter="$2" want="$3"; shift 3
  (( DRY_RUN )) && return 0
  local got="" i
  for ((i = 0; i < ${WAIT_TRIES:-90}; i++)); do
    got="$(aws_read "$@" 2>/dev/null | jq -r "$filter" || true)"
    if [[ "|$want|" == *"|$got|"* ]]; then ok "$what: $got"; return 0; fi
    sleep "${WAIT_SECONDS:-10}"
  done
  die "gave up waiting for $what to be '$want' (last seen: '${got:-nothing}')"
}

# The DNS records Amplify asks for, from get-domain-association's output on stdin, one
# "name value" CNAME pair a line. Each comes as "name CNAME value" (the subdomain's may leave the name
# out), with the name either in full or relative to the zone.
amplify_dns_records() {
  jq -r --arg zone "$DNS_ZONE" '
    def fqdn: if . == "" then $zone elif endswith(".") then rtrimstr(".")
              elif . == $zone or endswith("." + $zone) then . else . + "." + $zone end;
    def record($default): split(" ") | map(select(. != "")) | index("CNAME") as $i
      | select($i != null and length > $i + 1)
      | "\(if $i > 0 then .[$i - 1] else $default end | fqdn) \(.[$i + 1] | rtrimstr("."))";
    [ (.domainAssociation.certificateVerificationDNSRecord // "" | record("")),
      (.domainAssociation.subDomains[]? | .subDomainSetting.prefix as $p | (.dnsRecord // "") | record($p)) ]
    | unique | .[]'
}

# Deletes a CloudFormation stack and waits until it's gone.
delete_stack() {
  local stack="$1" status
  status="$(stack_status "$stack")"
  [[ -n "$status" ]] || { ok "$stack isn't there"; return 0; }
  aws_write cloudformation delete-stack --stack-name "$stack"
  (( DRY_RUN )) && return 0
  local i
  for ((i = 0; i < ${WAIT_TRIES:-90}; i++)); do
    status="$(stack_status "$stack")"
    [[ -z "$status" ]] && { ok "Deleted $stack"; return 0; }
    [[ "$status" == DELETE_FAILED ]] && die "AWS couldn't delete $stack. CloudFormation > Stacks > $stack > Events says why."
    sleep "${WAIT_SECONDS:-10}"
  done
  die "gave up waiting for $stack to be deleted (last seen: $status)"
}
