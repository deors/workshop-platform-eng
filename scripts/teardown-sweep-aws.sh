#!/usr/bin/env bash
# teardown-sweep-aws.sh — lists what is left of one environment on AWS after
# its teardown's destroy, as sweep JSON for teardown-report.sh. It only
# reads: nothing is deleted.
#
# The environment's resource group is a saved tag query, and destroy deletes
# the group object with everything else, so the sweep runs the group's query
# itself through the tagging API (application, environment, platform). IAM is
# global and not in a regional query: roles are matched by name and checked
# by tag.
#
# Usage: teardown-sweep-aws.sh > sweep.json
#
# Inputs via environment:
#   APP_NAME, ENVIRONMENT  application and environment
#   AWS_REGION             region of the environment
#
# Requires: aws, jq.

set -euo pipefail

: "${APP_NAME:?}" "${ENVIRONMENT:?}" "${AWS_REGION:?}"

PLATFORM_TAG="platform-engineering"
GROUP_NAME="rg-${APP_NAME}-${ENVIRONMENT}"
R="--region ${AWS_REGION}"
REGION_ARGS=(--region "$AWS_REGION")

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

# Delete-by-hand command for a tagged resource, from its ARN:
# arn:<partition>:<service>:<region>:<account>:<resource>
delete_hint() {
  local arn="$1" service resource rtype rid
  service=$(cut -d: -f3 <<<"$arn")
  resource=$(cut -d: -f6- <<<"$arn")
  rtype="${resource%%[/:]*}"
  rid="${resource#*[/:]}"
  [[ "$resource" != *[/:]* ]] && { rtype=""; rid="$resource"; }
  case "${service}:${rtype}" in
    ecs:cluster)          echo "aws ecs delete-cluster --cluster ${rid} ${R}" ;;
    ecs:service)          echo "aws ecs delete-service --cluster ${rid%%/*} --service ${rid#*/} --force ${R}" ;;
    ecs:task-definition)  echo "aws ecs deregister-task-definition --task-definition ${arn} ${R} && aws ecs delete-task-definitions --task-definitions ${arn} ${R}" ;;
    elasticloadbalancing:loadbalancer) echo "aws elbv2 delete-load-balancer --load-balancer-arn ${arn} ${R}" ;;
    elasticloadbalancing:targetgroup)  echo "aws elbv2 delete-target-group --target-group-arn ${arn} ${R}" ;;
    elasticloadbalancing:listener|elasticloadbalancing:listener-rule) echo "deleted with its load balancer" ;;
    ec2:vpc)              echo "aws ec2 delete-vpc --vpc-id ${rid} ${R}" ;;
    ec2:subnet)           echo "aws ec2 delete-subnet --subnet-id ${rid} ${R}" ;;
    ec2:security-group)   echo "aws ec2 delete-security-group --group-id ${rid} ${R}" ;;
    ec2:route-table)      echo "aws ec2 delete-route-table --route-table-id ${rid} ${R}" ;;
    ec2:network-acl)      echo "aws ec2 delete-network-acl --network-acl-id ${rid} ${R}" ;;
    ec2:natgateway)       echo "aws ec2 delete-nat-gateway --nat-gateway-id ${rid} ${R}" ;;
    ec2:elastic-ip)       echo "aws ec2 release-address --allocation-id ${rid} ${R}" ;;
    ec2:internet-gateway) echo "aws ec2 detach-internet-gateway --internet-gateway-id ${rid} --vpc-id <vpc-id> ${R} && aws ec2 delete-internet-gateway --internet-gateway-id ${rid} ${R}" ;;
    ec2:vpc-endpoint)     echo "aws ec2 delete-vpc-endpoints --vpc-endpoint-ids ${rid} ${R}" ;;
    ec2:vpc-flow-log)     echo "aws ec2 delete-flow-logs --flow-log-ids ${rid} ${R}" ;;
    logs:log-group)       echo "aws logs delete-log-group --log-group-name ${rid%:\*} ${R}" ;;
    secretsmanager:secret) echo "aws secretsmanager delete-secret --secret-id ${arn} ${R}" ;;
    cognito-idp:userpool) echo "aws cognito-idp delete-user-pool --user-pool-id ${rid} ${R}" ;;
    acm:certificate)      echo "aws acm delete-certificate --certificate-arn ${arn} ${R}" ;;
    codedeploy:application) echo "aws deploy delete-application --application-name ${rid} ${R}" ;;
    codedeploy:deploymentgroup) echo "deleted with its CodeDeploy application" ;;
    kms:key)              echo "aws kms schedule-key-deletion --key-id ${arn} ${R}" ;;
    s3:)                  echo "aws s3 rb s3://${rid} --force" ;;
    resource-groups:group) echo "aws resource-groups delete-group --group ${rid} ${R}" ;;
    cloudwatch:alarm)     echo "aws cloudwatch delete-alarms --alarm-names ${rid} ${R}" ;;
    xray:sampling-rule)   echo "aws xray delete-sampling-rule --rule-name ${rid} ${R}" ;;
    *)                    echo "delete it in the ${service} console or CLI" ;;
  esac
}

add_item() {  # <file> <type> <name> <id> <delete>
  jq -nc --arg type "$2" --arg name "$3" --arg id "$4" --arg delete "$5" \
    '{type: $type, name: $name, id: $id, delete: $delete}' >> "$1"
}

# The tagging API keeps listing a resource for minutes after it is deleted.
# Succeeds only when the resource's own service confirms it is gone; any
# other answer, an unknown type or a failed call keeps the entry.
# shellcheck disable=SC2016  # JMESPath literals
is_gone() {  # <service> <type> <id> <arn>
  local service="$1" rtype="$2" rid="$3" arn="$4" out
  local -a cmd
  case "${service}:${rtype}" in
    ec2:natgateway)                    cmd=(aws ec2 describe-nat-gateways --nat-gateway-ids "$rid" --query 'NatGateways[0].State' --output text) ;;
    ec2:vpc)                           cmd=(aws ec2 describe-vpcs --vpc-ids "$rid" --query 'length(Vpcs)' --output text) ;;
    ec2:subnet)                        cmd=(aws ec2 describe-subnets --subnet-ids "$rid" --query 'length(Subnets)' --output text) ;;
    ec2:security-group)                cmd=(aws ec2 describe-security-groups --group-ids "$rid" --query 'length(SecurityGroups)' --output text) ;;
    ec2:route-table)                   cmd=(aws ec2 describe-route-tables --route-table-ids "$rid" --query 'length(RouteTables)' --output text) ;;
    ec2:network-acl)                   cmd=(aws ec2 describe-network-acls --network-acl-ids "$rid" --query 'length(NetworkAcls)' --output text) ;;
    ec2:internet-gateway)              cmd=(aws ec2 describe-internet-gateways --internet-gateway-ids "$rid" --query 'length(InternetGateways)' --output text) ;;
    ec2:elastic-ip)                    cmd=(aws ec2 describe-addresses --allocation-ids "$rid" --query 'length(Addresses)' --output text) ;;
    ec2:vpc-endpoint)                  cmd=(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids "$rid" --query 'VpcEndpoints[0].State' --output text) ;;
    ec2:vpc-flow-log)                  cmd=(aws ec2 describe-flow-logs --flow-log-ids "$rid" --query 'length(FlowLogs)' --output text) ;;
    ecs:cluster)                       cmd=(aws ecs describe-clusters --clusters "$arn" --query 'clusters[0].status || failures[0].reason' --output text) ;;
    ecs:service)                       cmd=(aws ecs describe-services --cluster "${rid%%/*}" --services "$arn" --query 'services[0].status || failures[0].reason' --output text) ;;
    elasticloadbalancing:loadbalancer) cmd=(aws elbv2 describe-load-balancers --load-balancer-arns "$arn" --query 'length(LoadBalancers)' --output text) ;;
    elasticloadbalancing:targetgroup)  cmd=(aws elbv2 describe-target-groups --target-group-arns "$arn" --query 'length(TargetGroups)' --output text) ;;
    elasticloadbalancing:listener)     cmd=(aws elbv2 describe-listeners --listener-arns "$arn" --query 'length(Listeners)' --output text) ;;
    logs:log-group)                    cmd=(aws logs describe-log-groups --log-group-name-prefix "$rid" --query "length(logGroups[?logGroupName=='${rid}'])" --output text) ;;
    secretsmanager:secret)             cmd=(aws secretsmanager describe-secret --secret-id "$arn" --query 'DeletedDate && `"0"` || `"1"`' --output text) ;;
    cognito-idp:userpool)              cmd=(aws cognito-idp describe-user-pool --user-pool-id "$rid" --query 'length([UserPool.Id])' --output text) ;;
    acm:certificate)                   cmd=(aws acm describe-certificate --certificate-arn "$arn" --query 'length([Certificate.CertificateArn])' --output text) ;;
    cloudwatch:alarm)                  cmd=(aws cloudwatch describe-alarms --alarm-names "$rid" --query 'length(MetricAlarms)' --output text) ;;
    xray:sampling-rule)                cmd=(aws xray get-sampling-rules --query "length(SamplingRuleRecords[?SamplingRule.RuleName=='${rid}'])" --output text) ;;
    codedeploy:application)            cmd=(aws deploy get-application --application-name "$rid" --query 'length([application.applicationName])' --output text) ;;
    s3:)                               cmd=(aws s3api head-bucket --bucket "$rid" --query '`"1"`' --output text) ;;
    *) return 1 ;;
  esac
  if out=$("${cmd[@]}" "${REGION_ARGS[@]}" 2>"$WORK/gone-err"); then
    [[ "$out" =~ ^(0|deleted|deleting|Deleted|INACTIVE|MISSING)$ ]]
  else
    grep -qE 'NotFound|NotFoundException|DoesNotExist|\(404\)|NoSuchBucket' "$WORK/gone-err"
  fi
}

# ── Tagged resources: the resource group's own query ───────────────────────
TAGGED="$WORK/tagged.ndjson"; : > "$TAGGED"
TAGGED_ERR=""
if ARNS=$(aws resourcegroupstaggingapi get-resources "${REGION_ARGS[@]}" \
            --tag-filters "Key=application,Values=${APP_NAME}" \
                          "Key=environment,Values=${ENVIRONMENT}" \
                          "Key=platform,Values=${PLATFORM_TAG}" \
            --query 'ResourceTagMappingList[].ResourceARN' --output text 2>"$WORK/err"); then
  while IFS= read -r ARN; do
    [[ -z "$ARN" || "$ARN" == "None" ]] && continue
    SERVICE=$(cut -d: -f3 <<<"$ARN")
    RESOURCE=$(cut -d: -f6- <<<"$ARN")
    RTYPE="${RESOURCE%%[/:]*}"
    RID="${RESOURCE#*[/:]}"
    [[ "$RESOURCE" != *[/:]* ]] && { RTYPE=""; RID="$RESOURCE"; }
    RID="${RID%:\*}"
    # The group object itself is deleted by the teardown's next job.
    if [[ "${SERVICE}:${RTYPE}" == "resource-groups:group" && "$RID" == "$GROUP_NAME" ]]; then
      continue
    fi
    # Revisions being deleted stay listed until ECS finishes.
    if [[ "${SERVICE}:${RTYPE}" == "ecs:task-definition" ]]; then
      STATUS=$(aws ecs describe-task-definition --task-definition "$ARN" "${REGION_ARGS[@]}" \
                 --query 'taskDefinition.status' --output text 2>/dev/null || echo "")
      [[ "$STATUS" == "DELETE_IN_PROGRESS" ]] && continue
    fi
    is_gone "$SERVICE" "$RTYPE" "$RID" "$ARN" && continue
    add_item "$TAGGED" "${SERVICE}${RTYPE:+ ${RTYPE}}" "$RID" "$ARN" "$(delete_hint "$ARN")"
  done < <(tr '\t' '\n' <<<"$ARNS")
else
  TAGGED_ERR=$(tr '\n' ' ' <"$WORK/err")
fi

# ── IAM roles: global, outside the regional query ──────────────────────────
# The platform's IAM policy (setup/aws-policies/platform-eng-scoped-iam.json)
# lets an environment create roles under these names only.
ROLE_PREFIXES="ecs-exec ecs-task role-flow-logs role-codedeploy"
ROLES="$WORK/roles.ndjson"; : > "$ROLES"
ROLES_ERR=""
SUFFIX=$(tr '[:upper:]' '[:lower:]' <<<"${APP_NAME}-${ENVIRONMENT}")
for PREFIX in $ROLE_PREFIXES; do
  ROLE="${PREFIX}-${SUFFIX}"
  if ! ROLE_JSON=$(aws iam get-role --role-name "$ROLE" --output json 2>"$WORK/err"); then
    grep -q "NoSuchEntity" "$WORK/err" || ROLES_ERR+="${ROLE}: $(tr '\n' ' ' <"$WORK/err") "
    continue
  fi
  if jq -e --arg a "$APP_NAME" --arg e "$ENVIRONMENT" '
       (.Role.Tags // []) | map({key: .Key, value: .Value}) | from_entries as $t
       | $t.application == $a and $t.environment == $e' <<<"$ROLE_JSON" >/dev/null; then
    ROLE_ARN=$(jq -r '.Role.Arn' <<<"$ROLE_JSON")
    # The tag query may list roles too (in us-east-1); keep one entry.
    grep -qF "\"id\":\"${ROLE_ARN}\"" "$TAGGED" && continue
    add_item "$ROLES" "iam role" "$ROLE" "$ROLE_ARN" \
      "aws iam list-attached-role-policies --role-name ${ROLE} (detach each), aws iam list-role-policies --role-name ${ROLE} (delete each), then aws iam delete-role --role-name ${ROLE}"
  fi
done
ROLES_ERR="${ROLES_ERR% }"

jq -n \
  --arg app "$APP_NAME" --arg env "$ENVIRONMENT" --arg tag "$PLATFORM_TAG" --arg region "$AWS_REGION" \
  --arg group "$GROUP_NAME" --arg tagged_err "$TAGGED_ERR" --arg roles_err "$ROLES_ERR" \
  --slurpfile tagged "$TAGGED" --slurpfile roles "$ROLES" '
  {
    sections: [
      { title: "Resources matching the resource group query",
        note: "Resource group `\($group)` is a saved tag query (`application=\($app)`, `environment=\($env)`, `platform=\($tag)`) in `\($region)`; the same query was run through the tagging API. Delete in dependency order: ECS services, load balancer and NAT gateway first, then the rest of the VPC.",
        leftover: true, error: $tagged_err, items: $tagged },
      { title: "IAM roles",
        note: "IAM is global and not in the regional query: the role names the platform policy allows for this environment (`ecs-exec-`, `ecs-task-`, `role-flow-logs-`, `role-codedeploy-` + `\($app)-\($env)`), when their `application` / `environment` tags match.",
        leftover: true, error: $roles_err, items: $roles }
    ],
    notes: [
      "Untagged resources AWS creates on its own are not in the query: the Container Insights log group `/aws/ecs/containerinsights/\($app)-\($env)/performance`, CodeDeploy task sets and the network interfaces of ECS tasks and the load balancer. The first is removed by the teardown when destroy ran; the others go with their service, load balancer or VPC.",
      "Resources the application added without the platform tags, or in another region, are not listed.",
      "Entries the tagging API still lists after deletion are left out when their own service confirms they are gone; one whose check failed, or of a type not checked (KMS keys), may already be gone: check before deleting it by hand."
    ]
  }'
