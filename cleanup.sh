#!/usr/bin/env bash
#
# Remove everything deploy.sh created.
#
#   ./cleanup.sh
#
# Reads deployment-info.txt, asks you to confirm, then deletes the API, the
# function, its log group and the site bucket with its objects.
#
# The IAM role is not touched by default, because it may be shared. Pass
# --with-role to delete ContactFormLambdaRole and its inline policy too.
#
# There is no undo.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
INFO="$ROOT/deployment-info.txt"
REGION="${AWS_REGION:-eu-west-2}"
WITH_ROLE=0

[ "${1:-}" = "--with-role" ] && WITH_ROLE=1

if [ ! -f "$INFO" ]; then
  echo "No deployment-info.txt found. Nothing to clean up, or it was written elsewhere." >&2
  exit 1
fi

API_ID=$(awk -F': ' '/^API Gateway ID:/ {print $2}' "$INFO")
ENDPOINT=$(awk -F': ' '/^API Endpoint:/ {print $2}' "$INFO")
FUNCTION_NAME=$(awk -F': ' '/^Lambda Function:/ {print $2}' "$INFO")
ROLE_NAME=$(awk -F': ' '/^Role:/ {print $2}' "$INFO")
BUCKET=$(awk -F': ' '/^Bucket:/ {print $2}' "$INFO")
REGION=$(awk -F': ' '/^Region:/ {print $2}' "$INFO")

echo "This will permanently remove:"
echo "  API Gateway:  $API_ID ($ENDPOINT)"
echo "  Lambda:       $FUNCTION_NAME and its log group"
echo "  S3 bucket:    $BUCKET and every object in it"
if [ "$WITH_ROLE" = "1" ]; then
  echo "  IAM role:     $ROLE_NAME"
fi
echo
read -r -p "Type the function name to confirm: " ANSWER
[ "$ANSWER" = "$FUNCTION_NAME" ] || { echo "Aborted."; exit 1; }

FAILED=0

echo "Deleting the API"
aws apigateway delete-rest-api --region "$REGION" --rest-api-id "$API_ID" >/dev/null 2>&1 || true
if aws apigateway get-rest-api --region "$REGION" --rest-api-id "$API_ID" >/dev/null 2>&1; then
  echo "  API still exists" >&2
  FAILED=1
else
  echo "  API deleted"
fi

echo "Deleting the function"
aws lambda delete-function --region "$REGION" --function-name "$FUNCTION_NAME" >/dev/null 2>&1 || true
if aws lambda get-function --region "$REGION" --function-name "$FUNCTION_NAME" >/dev/null 2>&1; then
  echo "  function still exists" >&2
  FAILED=1
else
  echo "  function deleted"
fi

echo "Deleting the log group"
aws logs delete-log-group --region "$REGION" --log-group-name "/aws/lambda/$FUNCTION_NAME" >/dev/null 2>&1 || true
if aws logs describe-log-groups --region "$REGION" \
  --log-group-name-prefix "/aws/lambda/$FUNCTION_NAME" \
  --query 'length(logGroups)' --output text 2>/dev/null | grep -q '^[1-9]'; then
  echo "  log group still exists" >&2
  FAILED=1
else
  echo "  log group deleted"
fi

if [ -n "$BUCKET" ] && [ "$BUCKET" != "not published" ]; then
  if aws s3api head-bucket --bucket "$BUCKET" --region "$REGION" >/dev/null 2>&1; then
    echo "Emptying the bucket"
    # Pass the region explicitly. The high level s3 commands otherwise use the
    # profile default, and a bucket in another region fails to delete without
    # saying so clearly.
    aws s3 rm "s3://$BUCKET" --recursive --only-show-errors --region "$REGION" >/dev/null 2>&1 || true
    echo "Deleting the bucket"
    aws s3 rb "s3://$BUCKET" --force --only-show-errors --region "$REGION" >/dev/null 2>&1 || true

    # Trust the bucket itself, not the exit code of the delete. A silent
    # failure here used to be reported as "already gone".
    if aws s3api head-bucket --bucket "$BUCKET" --region "$REGION" >/dev/null 2>&1; then
      echo "  bucket still exists: aws s3 rb s3://$BUCKET --region $REGION" >&2
      FAILED=1
    else
      echo "  bucket deleted"
    fi
  else
    echo "  bucket already gone"
  fi
fi

if [ "$WITH_ROLE" = "1" ]; then
  echo "Deleting the IAM role"
  aws iam delete-role-policy --role-name "$ROLE_NAME" --policy-name SESSendPolicy 2>/dev/null || true
  aws iam detach-role-policy --role-name "$ROLE_NAME" \
    --policy-arn "arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole" 2>/dev/null || true
  if aws iam delete-role --role-name "$ROLE_NAME" 2>/dev/null; then
    echo "  role deleted"
  elif aws iam get-role --role-name "$ROLE_NAME" >/dev/null 2>&1; then
    echo "  role still exists, check its remaining policies" >&2
    FAILED=1
  else
    echo "  role already gone"
  fi
fi

rm -f "$ROOT/deployment-info.txt" "$ROOT/frontend/config.js" "$ROOT/function.zip"

if [ "$FAILED" = "1" ]; then
  echo "Cleanup finished with leftovers, see the messages above" >&2
  exit 1
fi

echo "Cleanup complete"
