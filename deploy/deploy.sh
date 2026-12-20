#!/usr/bin/env bash
# Puts the current code online: the chat (API Gateway WebSocket API, Lambda, DynamoDB) first, then
# the page (AWS Amplify) with the chat's address written into config.js. setup.sh runs it at the end,
# and the Deploy workflow runs it after every merge.
#
#   ./deploy.sh --dry-run        check everything builds and show what would go out, change nothing on AWS
#   ./deploy.sh                  deploy
#   ./deploy.sh --site-only      upload the page again without touching the chat
#   ./deploy.sh --skip-install   use the packages already installed (faster when nothing changed)
#   ./deploy.sh --yes            don't ask before changes to permissions
#
# Needs Node.js 22 with npm, plus zip.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SITE_ONLY=0
SKIP_INSTALL=0
WORK=""

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

parse_common_flags "$@"
set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}
while (($#)); do
  case "$1" in
    --site-only) SITE_ONLY=1 ;;
    --skip-install) SKIP_INSTALL=1 ;;
    --from-setup) QUIET=1 ;;
    -h|--help) usage ;;
    *) warn "unknown option $1"; usage 1 ;;
  esac
  shift
done

cleanup() { [[ -n "$WORK" ]] && rm -rf "$WORK"; return 0; }
trap cleanup EXIT

install_packages() {
  step "Packages"
  if (( SKIP_INSTALL )); then note "Skipped (--skip-install)"; return 0; fi
  # The CDK bundles the Lambda code from backend/, so it needs that folder's packages too.
  npm_install backend
  npm_install infra
}

deploy_stacks() {
  local stacks=("$SITE_STACK" "$CHAT_STACK")
  if (( SITE_ONLY )); then
    stacks=("$SITE_STACK")
    [[ -n "$(stack_status "$SITE_STACK")" ]] || die "the page isn't set up yet. Run ./setup.sh."
  fi
  step "Chat and page settings (AWS CDK: ${stacks[*]})"
  if (( DRY_RUN )); then
    local log
    log="$(cdk synth --quiet "${stacks[@]}" --exclusively 2>&1)" || { printf '%s\n' "$log" >&2; die "the stacks don't build"; }
    ok "The stacks build (cdk synth)"
    note "[dry run] cdk deploy ${stacks[*]} --exclusively"
    return 0
  fi
  local approval=broadening
  (( ASSUME_YES )) && approval=never
  cdk deploy "${stacks[@]}" --exclusively --require-approval "$approval" --progress events
  ok "Deployed"
}

build_site() {
  step "Get the page ready"
  SOCKET_URL="$(stack_output "$CHAT_STACK" SocketUrl)"
  if [[ -z "$SOCKET_URL" ]]; then
    (( DRY_RUN )) || die "the chat's address isn't known. Is $CHAT_STACK deployed? Run ./setup.sh."
    SOCKET_URL="wss://example.execute-api.$REGION.amazonaws.com/live"
    note "[dry run] the chat isn't there yet, so this uses a stand-in address"
  fi
  [[ "$SOCKET_URL" =~ ^wss://[A-Za-z0-9.-]+(/[A-Za-z0-9_-]+)?/?$ ]] || die "the chat's address looks wrong: $SOCKET_URL"
  WORK="$(mktemp -d)"
  cp -R "$REPO_ROOT/web" "$WORK/site"
  printf '// Written by deploy/deploy.sh.\nwindow.CHAT_CONFIG = { socketUrl: "%s" };\n' "$SOCKET_URL" > "$WORK/site/config.js"
  (cd "$WORK/site" && zip -qr "$WORK/site.zip" .)
  ok "Ready, connecting to $SOCKET_URL ($(du -h "$WORK/site.zip" | cut -f1) zipped)"
}

upload_site() {
  step "Upload the page to Amplify"
  local app_id job
  app_id="$(stack_output "$SITE_STACK" AppId)"
  if (( DRY_RUN )); then
    note "[dry run] aws amplify create-deployment --app-id ${app_id:-<new app>} --branch-name $SITE_BRANCH, upload, start-deployment"
    return 0
  fi
  [[ -n "$app_id" ]] || die "the Amplify app isn't known. Is $SITE_STACK deployed?"
  job="$(aws_write amplify create-deployment --app-id "$app_id" --branch-name "$SITE_BRANCH")"
  # The upload address is signed; pass it to curl in a config file, so it isn't on a command line.
  "$CURL_BIN" -fsS --retry 3 -X PUT -H 'Content-Type: application/zip' --upload-file "$WORK/site.zip" \
    -K <(jq -r '"url = \"\(.zipUploadUrl)\""' <<<"$job") >/dev/null
  local job_id
  job_id="$(jq -r .jobId <<<"$job")"
  aws_write amplify start-deployment --app-id "$app_id" --branch-name "$SITE_BRANCH" --job-id "$job_id" >/dev/null
  wait_for "Amplify deploy $job_id" .job.summary.status "SUCCEED|FAILED|CANCELLED" \
    amplify get-job --app-id "$app_id" --branch-name "$SITE_BRANCH" --job-id "$job_id"
  [[ "$(aws_read amplify get-job --app-id "$app_id" --branch-name "$SITE_BRANCH" --job-id "$job_id" \
    | jq -r .job.summary.status)" == SUCCEED ]] || die "Amplify didn't publish the page. See the app's deploys in the Amplify console."
}

# Checks the page answers and points at the chat. A first deploy can take a minute.
check_online() {
  step "Check it answers"
  (( DRY_RUN )) && { note "[dry run] would check the page and its config.js"; return 0; }
  local site
  site="$(stack_output "$SITE_STACK" SiteUrl)"
  "$CURL_BIN" -fsS --retry 6 --retry-delay 10 --retry-all-errors -o /dev/null "$site/" \
    || die "the page at $site doesn't answer"
  "$CURL_BIN" -fsS --retry 6 --retry-delay 10 --retry-all-errors "$site/config.js" | grep -qF "$SOCKET_URL" \
    || die "the page at $site isn't pointing at $SOCKET_URL yet. Try ./deploy.sh --site-only."
  ok "Page: $site (open it and send a message to try the chat)"
  if [[ -n "$DOMAIN" ]] && "$CURL_BIN" -fsS -o /dev/null --max-time 10 "https://$DOMAIN/" 2>/dev/null; then
    ok "Page: https://$DOMAIN"
  fi
}

if [[ -n "${QUIET:-}" ]]; then preflight quiet; else preflight; fi
need_node
command -v zip >/dev/null || die "zip isn't installed. See deploy/README.md."
install_packages
deploy_stacks
build_site
upload_site
check_online
step "Done"
