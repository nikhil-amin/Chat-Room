#!/usr/bin/env bash
# Shows what Chat-Room has on AWS right now and roughly what it costs a month. Changes nothing.
#
#   ./status.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

usage() { sed -n '2,4p' "$0" | sed 's/^# \{0,1\}//'; exit "${1:-0}"; }
parse_common_flags "$@"
for arg in ${REST_ARGS[@]+"${REST_ARGS[@]}"}; do
  case "$arg" in -h|--help) usage ;; *) warn "unknown option $arg"; usage 1 ;; esac
done
preflight

step "Stacks (AWS CloudFormation)"
for stack in CDKToolkit "$GITHUB_STACK" "$SITE_STACK" "$CHAT_STACK"; do
  say "  $stack: $(stack_status "$stack" | grep . || echo "not there")"
done

step "Chat"
socket="$(stack_output "$CHAT_STACK" SocketUrl)"
if [[ -n "$socket" ]]; then
  say "  WebSocket address: $socket"
  table="$(stack_output "$CHAT_STACK" MessagesTable)"
  if [[ -n "$table" ]]; then
    say "  Messages kept (roughly, DynamoDB updates this every few hours): $(aws_read dynamodb describe-table --table-name "$table" | jq -r '.Table.ItemCount')"
  fi
  say "  Logs: CloudWatch > Log groups > $LOG_GROUP, or: aws logs tail $LOG_GROUP --follow --region $REGION"
else
  say "  Not deployed"
fi

step "Page"
app_id="$(stack_output "$SITE_STACK" AppId)"
if [[ -n "$app_id" ]]; then
  say "  $(stack_output "$SITE_STACK" SiteUrl)"
  last="$(aws_read amplify list-jobs --app-id "$app_id" --branch-name "$SITE_BRANCH" --max-items 1 \
    | jq -r '.jobSummaries[0] // empty | "\(.status), \(.startTime | tostring | .[:16])"')"
  say "  Last deploy: ${last:-none yet}"
  if [[ -n "$DOMAIN" ]]; then
    if exists amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE"; then
      say "  https://$DOMAIN: $(aws_read amplify get-domain-association --app-id "$app_id" --domain-name "$DNS_ZONE" \
        | jq -r '.domainAssociation.domainStatus') (AVAILABLE means it works; ./setup.sh shows the DNS records again)"
    else
      say "  https://$DOMAIN: not added yet (./setup.sh adds it)"
    fi
  fi
else
  say "  Not deployed"
fi

step "GitHub deploys"
role="$(stack_output "$GITHUB_STACK" DeployRoleArn)"
if [[ -n "$role" ]]; then say "  Through $role"; else say "  Not set up"; fi

step "Rough monthly cost"
say "  About \$0 to \$1 while the room stays small. API Gateway bills per message and per connected"
say "  minute (about \$1 per million messages and \$0.25 per million minutes in US prices, a little more"
say "  in Sydney), and its free tier covers 1 million messages and 750,000 minutes a month for a new"
say "  account's first 12 months. Lambda, DynamoDB on-demand and Amplify's Basic plan stay inside their"
say "  free allowances at this size. AWS Settings > Billing has the real numbers."
