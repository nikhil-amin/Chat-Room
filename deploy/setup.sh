#!/usr/bin/env bash
# Builds Chat-Room's whole AWS setup, or fills in whatever part of it is missing, then deploys the
# current code (deploy.sh). Safe to run again: anything that already exists is checked and left in place.
#
#   ./setup.sh --dry-run            show what it would do, change nothing
#   ./setup.sh                      build or check everything, and deploy
#   ./setup.sh --yes                don't ask before each change
#   ./setup.sh --no-github          print the GitHub settings instead of setting them
#
# What it makes, in the project's Region:
#   CDK bootstrap    the CDKToolkit stack that the AWS CDK deploys through (once per account and Region)
#   IAM              a role GitHub Actions can use to deploy after a merge, with no keys stored in GitHub
#   Amplify          the page (ChatRoom-Site), with DOMAIN as its address if you set one
#   Chat             API Gateway WebSocket API, Lambda and two DynamoDB tables (ChatRoom-Chat)
#   GitHub           the Deploy workflow's settings, with the GitHub CLI if it's signed in
#   Cloudflare       the DNS records for DOMAIN, if DOMAIN and CLOUDFLARE_API_TOKEN are set
#
# There are no secrets to set up: the chat needs no database password or sign-in key.
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"


usage() { sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }

parse_common_flags "$@"
set -- ${REST_ARGS[@]+"${REST_ARGS[@]}"}
while (($#)); do
  case "$1" in
    -h|--help) usage ;;
    *) warn "unknown option $1"; usage 1 ;;
  esac
  shift
done


ensure_bootstrap() {
  step "AWS CDK bootstrap (CDKToolkit) in $REGION"
  local status
  status="$(stack_status CDKToolkit)"
  if [[ "$status" == *_COMPLETE && "$status" != *DELETE* && "$status" != *ROLLBACK_COMPLETE ]]; then
    ok "Already there ($status)"
  elif (( DRY_RUN )); then
    note "[dry run] cdk bootstrap aws://$ACCOUNT_ID/$REGION (a stack with a bucket and roles the CDK deploys through)"
  else
    cdk bootstrap "aws://$ACCOUNT_ID/$REGION" --tags "app=$APP"
    ok "Bootstrapped"
  fi
}

# GitHub's sign-in provider can only exist once per AWS account. If something else made it, the
# stack uses it instead of making another.
oidc_provider_exists_elsewhere() {
  local arn="arn:aws:iam::${ACCOUNT_ID}:oidc-provider/token.actions.githubusercontent.com"
  aws_read iam list-open-id-connect-providers | jq -e --arg a "$arn" '.OpenIDConnectProviderList[] | select(.Arn == $a)' >/dev/null \
    || return 1
  [[ -n "$(stack_status "$GITHUB_STACK")" ]] || return 0
  ! aws_read cloudformation describe-stack-resources --stack-name "$GITHUB_STACK" \
    | jq -e '.StackResources[] | select(.ResourceType | test("OpenIdConnectProvider|OIDCProvider"))' >/dev/null
}

ensure_github_role() {
  step "The role GitHub Actions deploys with ($GITHUB_STACK)"
  GITHUB_OIDC_PROVIDER_EXISTS=false
  if oidc_provider_exists_elsewhere; then
    GITHUB_OIDC_PROVIDER_EXISTS=true
    note "This account already has GitHub's sign-in provider, so the role uses that one"
  fi
  if (( DRY_RUN )); then
    note "[dry run] cdk deploy $GITHUB_STACK: a role only $GITHUB_REPO's $GITHUB_BRANCH branch can use"
    return 0
  fi
  local approval=broadening
  (( ASSUME_YES )) && approval=never
  cdk deploy "$GITHUB_STACK" --exclusively --require-approval "$approval" --progress events
  ok "Deployed"
}

deploy_app() {
  local args=(--from-setup)
  (( DRY_RUN )) && args+=(--dry-run)
  (( ASSUME_YES )) && args+=(--yes)
  "$SCRIPT_DIR/deploy.sh" "${args[@]}"
}

# The site's own address on Amplify. Amplify asks for two DNS records: one that proves the domain is
# yours (for the HTTPS certificate), and the address itself.
DNS_RECORDS=""
ensure_domain() {
  [[ -n "$DOMAIN" ]] || return 0
  step "Address $DOMAIN on Amplify"
  local app_id prefix assoc
  [[ "$DOMAIN" == *".$DNS_ZONE" ]] || die "DOMAIN $DOMAIN isn't inside DNS_ZONE $DNS_ZONE"
  prefix="${DOMAIN%".$DNS_ZONE"}"
  app_id="$(stack_output "$SITE_STACK" AppId)"
  if [[ -z "$app_id" ]]; then
    note "[dry run] once the site exists: aws amplify create-domain-association --domain-name $DNS_ZONE (prefix $prefix)"
    return 0
  fi
  if exists amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE"; then
    ok "Already added"
  else
    aws_write amplify create-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE" \
      --no-enable-auto-sub-domain --sub-domain-settings "prefix=$prefix,branchName=$SITE_BRANCH" >/dev/null
    ok "Added (Amplify gets an HTTPS certificate for it once the DNS records below are in place)"
    (( DRY_RUN )) && return 0
  fi
  # Amplify takes a moment to work out the records.
  WAIT_TRIES=30 wait_for "Domain records ready" \
    '.domainAssociation | if (.certificateVerificationDNSRecord // "") != "" or .domainStatus == "AVAILABLE" then "ready" else .domainStatus end' \
    ready amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE"
  assoc="$(aws_read amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE")"
  DNS_RECORDS="$(amplify_dns_records <<<"$assoc")"
  note "Status: $(jq -r .domainAssociation.domainStatus <<<"$assoc")"
}

ensure_dns() {
  [[ -n "$DOMAIN" ]] || return 0
  step "DNS records in Cloudflare ($DNS_ZONE)"
  if [[ -z "$DNS_RECORDS" ]]; then
    note "[dry run] the CNAME records Amplify asks for, once the site exists"
    return 0
  fi
  local name value
  if [[ -z "${CLOUDFLARE_API_TOKEN:-}" ]]; then
    note "Add these CNAME records in Cloudflare, DNS for $DNS_ZONE, proxy status DNS only (grey cloud):"
    while read -r name value; do note "  $name  ->  $value"; done <<<"$DNS_RECORDS"
    note "Or set CLOUDFLARE_API_TOKEN and run this again."
    return 0
  fi
  local zone record id content body
  zone="$(cloudflare "zones?name=$DNS_ZONE" | jq -r '.result[0].id // empty')"
  [[ -n "$zone" ]] || die "Cloudflare has no zone $DNS_ZONE that this token can see"
  while read -r name value; do
    record="$(cloudflare "zones/$zone/dns_records?type=CNAME&name=$name" | jq -c '.result[0] // {}')"
    id="$(jq -r '.id // empty' <<<"$record")"
    content="$(jq -r '.content // empty' <<<"$record")"
    body="$(jq -nc --arg n "$name" --arg c "$value" \
      '{type:"CNAME", name:$n, content:$c, ttl:1, proxied:false, comment:"Chat-Room on AWS Amplify"}')"
    if [[ "$content" == "$value" ]]; then
      ok "$name already points at $value"
    elif (( DRY_RUN )); then
      note "[dry run] would $([[ -n "$id" ]] && echo change || echo create) $name -> $value (now: ${content:-none})"
    elif [[ -n "$id" ]]; then
      cloudflare "zones/$zone/dns_records/$id" -X PATCH --data "$body" >/dev/null
      ok "Changed $name from $content to $value"
    else
      cloudflare "zones/$zone/dns_records" -X POST --data "$body" >/dev/null
      ok "Created $name -> $value"
    fi
  done <<<"$DNS_RECORDS"
}

ensure_github() {
  step "GitHub deploy settings for $GITHUB_REPO"
  local role
  role="$(stack_output "$GITHUB_STACK" DeployRoleArn)"
  if [[ -z "$role" ]]; then
    note "[dry run] AWS_DEPLOY_ROLE_ARN (the role above), AWS_REGION=$REGION, SITE_DOMAIN=${DOMAIN:-none}"
    return 0
  fi
  if (( DRY_RUN )); then
    note "[dry run] AWS_DEPLOY_ROLE_ARN=$role, AWS_REGION=$REGION, SITE_DOMAIN=${DOMAIN:-none}"
  elif (( GITHUB )); then
    "$GH_BIN" variable set AWS_DEPLOY_ROLE_ARN --body "$role" --repo "$GITHUB_REPO" </dev/null
    "$GH_BIN" variable set AWS_REGION --body "$REGION" --repo "$GITHUB_REPO" </dev/null
    "$GH_BIN" variable set SITE_DOMAIN --body "${DOMAIN:-none}" --repo "$GITHUB_REPO" </dev/null
    ok "Set AWS_DEPLOY_ROLE_ARN, AWS_REGION and SITE_DOMAIN. Merges to $GITHUB_BRANCH now deploy."
  else
    note "In GitHub, Settings > Secrets and variables > Actions > Variables (or sign in with: gh auth login, and run again):"
    note "  AWS_DEPLOY_ROLE_ARN   $role"
    note "  AWS_REGION            $REGION"
    note "  SITE_DOMAIN           ${DOMAIN:-none}"
    note "None of these is a secret. Merges to $GITHUB_BRANCH deploy once they're set."
  fi
}

preflight
need_node
step "Packages for the AWS CDK"
npm_install backend
npm_install infra
ensure_bootstrap
ensure_github_role
deploy_app
ensure_domain
ensure_dns
ensure_github

step "Done"
site="$(stack_output "$SITE_STACK" SiteUrl)"
say "  Page:  ${site:-<made on the first real run>}${DOMAIN:+, and https://$DOMAIN once its DNS records work (up to an hour)}"
say "  ./status.sh shows what's there and what it costs."
