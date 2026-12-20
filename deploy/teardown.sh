#!/usr/bin/env bash
# Takes Chat-Room offline, or removes all of it from AWS.
#
#   ./teardown.sh --dry-run        show what it would do, change nothing
#   ./teardown.sh                  take it offline: delete the chat (with its messages) and the page,
#                                  and stop deploys
#   ./teardown.sh --everything     take it offline, then also offer to delete the GitHub deploy role
#                                  and the AWS CDK bootstrap
#   ./teardown.sh --no-github      don't clear AWS_DEPLOY_ROLE_ARN in GitHub even if the GitHub CLI is signed in
#   ./teardown.sh --yes            don't ask the plain yes/no questions (deleting data still needs typing)
#
# Taking it offline saves very little: an idle chat costs close to nothing. The saved messages are
# deleted with the chat (they only live 30 days anyway). ./setup.sh brings it back empty, with a new
# amplifyapp.com address and a new WebSocket address.
#
# With CLOUDFLARE_API_TOKEN set, it also deletes the page's DNS records in Cloudflare. Without it, it
# lists them for you to delete.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

EVERYTHING=0

usage() { sed -n '2,16p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

parse_common_flags "$@"
set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}
while (($#)); do
  case "$1" in
    --everything) EVERYTHING=1 ;;
    -h|--help) usage ;;
    *) warn "unknown option $1"; usage 1 ;;
  esac
  shift
done

DNS_RECORDS=""

read_before_delete() {
  [[ -n "$DOMAIN" ]] || return 0
  local app_id
  app_id="$(stack_output "$SITE_STACK" AppId)"
  [[ -n "$app_id" ]] || return 0
  if exists amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE"; then
    DNS_RECORDS="$(aws_read amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE" \
      | amplify_dns_records)"
  fi
}

app_down() {
  step "The chat ($CHAT_STACK), with its saved messages"
  delete_stack "$CHAT_STACK"
  step "The page ($SITE_STACK)${DOMAIN:+, with its address $DOMAIN}"
  delete_stack "$SITE_STACK"
}

dns_down() {
  [[ -n "$DNS_RECORDS" ]] || return 0
  step "DNS records in Cloudflare ($DNS_ZONE)"
  local name value zone id
  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    note "Delete these CNAME records in Cloudflare, DNS for $DNS_ZONE, so the names don't point at"
    note "addresses AWS may give to someone else (or set CLOUDFLARE_API_TOKEN and run this again):"
    while read -r name value; do note "  $name  ->  $value"; done <<<"$DNS_RECORDS"
    return 0
  fi
  zone="$(cloudflare "zones?name=$DNS_ZONE" | jq -r '.result[0].id // empty')"
  [[ -n "$zone" ]] || die "Cloudflare has no zone $DNS_ZONE that this token can see"
  while read -r name value; do
    id="$(cloudflare "zones/$zone/dns_records?type=CNAME&name=$name" | jq -r '.result[0].id // empty')"
    if [[ -z "$id" ]]; then ok "$name was already gone"
    elif (( DRY_RUN )); then note "[dry run] would delete $name"
    else cloudflare "zones/$zone/dns_records/$id" -X DELETE >/dev/null; ok "Deleted $name"; fi
  done <<<"$DNS_RECORDS"
}

github_down() {
  step "GitHub deploys"
  if (( !GITHUB )); then
    note "The GitHub CLI isn't signed in here, so delete the AWS_DEPLOY_ROLE_ARN variable in $GITHUB_REPO"
    note "yourself (Settings > Secrets and variables > Actions > Variables). Deploys skip while it's gone."
    return 0
  fi
  if (( DRY_RUN )); then note "[dry run] would delete the AWS_DEPLOY_ROLE_ARN variable"; return 0; fi
  "$GH_BIN" variable delete AWS_DEPLOY_ROLE_ARN --repo "$GITHUB_REPO" </dev/null || true
  ok "Cleared AWS_DEPLOY_ROLE_ARN, so the Deploy workflow skips until setup.sh sets it again"
}

github_role_down() {
  step "The GitHub deploy role ($GITHUB_STACK)"
  [[ -n "$(stack_status "$GITHUB_STACK")" ]] || { ok "Isn't there"; return 0; }
  confirm "Delete it? GitHub Actions can't deploy until setup.sh makes it again." || { note "Kept."; return 0; }
  delete_stack "$GITHUB_STACK"
}

bootstrap_down() {
  step "AWS CDK bootstrap (CDKToolkit)"
  [[ -n "$(stack_status CDKToolkit)" ]] || { ok "Isn't there"; return 0; }
  local stack bucket
  # The stacks the CDK made are deleted through its roles, so those go first.
  for stack in "$CHAT_STACK" "$SITE_STACK" "$GITHUB_STACK"; do
    if (( !DRY_RUN )) && [[ -n "$(stack_status "$stack")" ]]; then
      note "Kept, because $stack is still there and AWS deletes it through the bootstrap's roles."
      return 0
    fi
  done
  bucket="$(stack_output CDKToolkit BucketName)"
  confirm_typed CDKToolkit "This deletes the AWS CDK's bucket and roles in $REGION. Any other CDK app in this
account and Region would stop deploying too. It costs a few cents a month at most if you keep it." \
    || { note "Kept."; return 0; }
  delete_stack CDKToolkit
  # The bootstrap keeps its bucket when the stack goes, so it's emptied (every version) and deleted here.
  if [[ -n "$bucket" ]] && exists s3api head-bucket --bucket "$bucket"; then
    local batch
    while :; do
      batch="$(aws_read s3api list-object-versions --bucket "$bucket" --max-items 1000 \
        | jq -c '{Objects: [((.Versions // [])[], (.DeleteMarkers // [])[]) | {Key, VersionId}], Quiet: true}')"
      [[ "$(jq '.Objects | length' <<<"$batch")" != 0 ]] || break
      aws_write s3api delete-objects --bucket "$bucket" --delete "$batch" >/dev/null
      (( ! DRY_RUN )) || break
    done
    aws_write s3api delete-bucket --bucket "$bucket"
    ok "Deleted the bucket $bucket"
  fi
}

preflight
say
if (( EVERYTHING )); then
  say "This takes Chat-Room off AWS. The page goes offline and the saved messages are deleted. You'll"
  say "be asked before the GitHub deploy role and the CDK bootstrap go."
else
  say "This takes Chat-Room offline until you run setup.sh again, and deletes the saved messages."
  say "The GitHub deploy role stays."
fi
confirm "Go ahead?" || die "Stopped. Nothing was changed."

read_before_delete
app_down
dns_down
github_down
if (( EVERYTHING )); then
  github_role_down
  bootstrap_down
fi

step "Done"
(( EVERYTHING )) || say "  To bring it back:  ./setup.sh"
say "  ./status.sh shows what's left. The AWS project itself is closed in AWS Settings > Projects."
