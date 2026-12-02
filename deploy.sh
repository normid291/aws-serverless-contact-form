#!/usr/bin/env bash
#
# Deploy the serverless contact form.
#
#   SES_SENDER=you@example.com ./deploy.sh
#
# Optional:
#   SES_RECIPIENT  Where messages are delivered. Defaults to SES_SENDER.
#   AWS_REGION     Defaults to eu-west-2.
#   ROLE_NAME      Existing Lambda execution role. Defaults to ContactFormLambdaRole.
#   BUCKET_NAME    Static site bucket. Defaults to <project>-<account id>.
#   SKIP_SITE      1 to leave the S3 site alone.
#
# Prerequisites, all outside this script:
#   1. The sender and recipient addresses are verified identities in SES.
#   2. The execution role exists, with AWSLambdaBasicExecutionRole attached and
#      an inline policy allowing ses:SendEmail on the sender identity.
#
# The script is safe to run again. It updates the function code and the site,
# reuses the existing API and stage, and creates a fresh API deployment.

set -euo pipefail

REGION="${AWS_REGION:-eu-west-2}"
PROJECT="aws-serverless-contact-form"
STAGE="prod"
FUNCTION_NAME="${FUNCTION_NAME:-ContactFormHandler}"
ROLE_NAME="${ROLE_NAME:-ContactFormLambdaRole}"
SES_SENDER="${SES_SENDER:-}"
SES_RECIPIENT="${SES_RECIPIENT:-$SES_SENDER}"
SKIP_SITE="${SKIP_SITE:-0}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

say() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mError: %s\033[0m\n' "$*" >&2; exit 1; }

[ -n "$SES_SENDER" ] || fail "Set SES_SENDER to the verified sending address, for example SES_SENDER=you@example.com $0"
[ "$SES_SENDER" != "you@example.com" ] || fail "SES_SENDER is still the placeholder"

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
BUCKET_NAME="${BUCKET_NAME:-$PROJECT-$ACCOUNT_ID}"

say "Account $ACCOUNT_ID, region $REGION"

# ---------------------------------------------------------------- checks ----
say "Checking the SES identities"
for address in $(printf '%s\n' "$SES_SENDER" "$SES_RECIPIENT" | awk '!seen[$0]++'); do
  if aws sesv2 get-email-identity --region "$REGION" --email-identity "$address" >/dev/null 2>&1; then
    echo "  verified: $address"
  else
    fail "$address is not a verified SES identity in $REGION. Verify it first, or SES will reject the send."
  fi
done

say "Checking the execution role $ROLE_NAME"
ROLE_ARN=$(aws iam get-role --role-name "$ROLE_NAME" --query 'Role.Arn' --output text 2>/dev/null) \
  || fail "Role $ROLE_NAME not found. Create it first; see the README section on the IAM role."
echo "  $ROLE_ARN"

# --------------------------------------------------------------- package ----
say "Packaging the function"
cd "$ROOT/lambda"
npm install --omit=dev --no-audit --no-fund --loglevel=error >/dev/null
rm -f "$ROOT/function.zip"
zip -qr "$ROOT/function.zip" index.js package.json node_modules
cd "$ROOT"
echo "  function.zip $(du -h "$ROOT/function.zip" | cut -f1)"

# ---------------------------------------------------------------- lambda ----
say "Deploying the function"
ENVIRONMENT="Variables={SES_SENDER=$SES_SENDER,SES_RECIPIENT=$SES_RECIPIENT}"

if aws lambda get-function --region "$REGION" --function-name "$FUNCTION_NAME" >/dev/null 2>&1; then
  echo "  function exists, updating code and configuration"
  aws lambda update-function-code \
    --region "$REGION" \
    --function-name "$FUNCTION_NAME" \
    --zip-file "fileb://$ROOT/function.zip" >/dev/null
  aws lambda wait function-updated --region "$REGION" --function-name "$FUNCTION_NAME"
  aws lambda update-function-configuration \
    --region "$REGION" \
    --function-name "$FUNCTION_NAME" \
    --runtime nodejs22.x \
    --handler index.handler \
    --timeout 30 \
    --memory-size 256 \
    --environment "$ENVIRONMENT" >/dev/null
else
  echo "  creating the function"
  aws lambda create-function \
    --region "$REGION" \
    --function-name "$FUNCTION_NAME" \
    --runtime nodejs22.x \
    --role "$ROLE_ARN" \
    --handler index.handler \
    --zip-file "fileb://$ROOT/function.zip" \
    --timeout 30 \
    --memory-size 256 \
    --environment "$ENVIRONMENT" \
    --tags "Project=$PROJECT,ManagedBy=opencode,Environment=demo" >/dev/null
fi
aws lambda wait function-active --region "$REGION" --function-name "$FUNCTION_NAME"
FUNCTION_ARN=$(aws lambda get-function --region "$REGION" --function-name "$FUNCTION_NAME" \
  --query 'Configuration.FunctionArn' --output text)
echo "  $FUNCTION_ARN"

# ------------------------------------------------------------------- api ----
API_NAME="ContactFormAPI"
API_ID=$(aws apigateway get-rest-apis --region "$REGION" \
  --query "items[?name=='$API_NAME'].id | [0]" --output text)

if [ -z "$API_ID" ] || [ "$API_ID" = "None" ]; then
  say "Creating the REST API"
  API_ID=$(aws apigateway create-rest-api --region "$REGION" \
    --name "$API_NAME" \
    --description "Contact form endpoint" \
    --endpoint-configuration types=REGIONAL \
    --tags "Project=$PROJECT,ManagedBy=opencode,Environment=demo" \
    --query 'id' --output text)
else
  say "Reusing the REST API $API_ID"
fi

ROOT_ID=$(aws apigateway get-resources --region "$REGION" --rest-api-id "$API_ID" \
  --query "items[?path=='/'].id | [0]" --output text)

RESOURCE_ID=$(aws apigateway get-resources --region "$REGION" --rest-api-id "$API_ID" \
  --query "items[?path=='/contact'].id | [0]" --output text || true)

if [ -z "$RESOURCE_ID" ] || [ "$RESOURCE_ID" = "None" ]; then
  say "Creating /contact"
  RESOURCE_ID=$(aws apigateway create-resource --region "$REGION" \
    --rest-api-id "$API_ID" --parent-id "$ROOT_ID" --path-part contact \
    --query 'id' --output text)
fi

say "Wiring POST and OPTIONS"
aws apigateway put-method --region "$REGION" --rest-api-id "$API_ID" --resource-id "$RESOURCE_ID" \
  --http-method POST --authorization-type NONE >/dev/null
aws apigateway put-method --region "$REGION" --rest-api-id "$API_ID" --resource-id "$RESOURCE_ID" \
  --http-method OPTIONS --authorization-type NONE >/dev/null || true

aws apigateway put-integration --region "$REGION" --rest-api-id "$API_ID" --resource-id "$RESOURCE_ID" \
  --http-method POST --type AWS_PROXY --integration-http-method POST \
  --uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$FUNCTION_ARN/invocations" >/dev/null

# OPTIONS is handled by the function too, not by a MOCK integration, so the
# CORS headers come from one place: the handler.
aws apigateway put-integration --region "$REGION" --rest-api-id "$API_ID" --resource-id "$RESOURCE_ID" \
  --http-method OPTIONS --type AWS_PROXY --integration-http-method POST \
  --uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$FUNCTION_ARN/invocations" >/dev/null

say "Allowing API Gateway to invoke the function"
aws lambda add-permission --region "$REGION" --function-name "$FUNCTION_NAME" \
  --statement-id apigateway-invoke --action lambda:InvokeFunction \
  --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*/*/contact" >/dev/null 2>&1 \
  && echo "  permission added" \
  || echo "  permission already present"

say "Deploying stage $STAGE"
aws apigateway create-deployment --region "$REGION" --rest-api-id "$API_ID" \
  --stage-name "$STAGE" --description "Deployment $(date -u +%Y-%m-%dT%H:%M:%SZ)" >/dev/null

# A public form that sends email should not accept unlimited bursts.
aws apigateway update-stage --region "$REGION" --rest-api-id "$API_ID" --stage-name "$STAGE" \
  --patch-operations op=replace,path='/*/*/throttling/rateLimit',value=5 \
                     op=replace,path='/*/*/throttling/burstLimit',value=10 >/dev/null
echo "  throttling: 5 requests per second, burst 10"

API_ENDPOINT="https://$API_ID.execute-api.$REGION.amazonaws.com/$STAGE/contact"

# ------------------------------------------------------------------ site ----
if [ "$SKIP_SITE" != "1" ]; then
  say "Publishing the static page to S3"

  if aws s3api head-bucket --bucket "$BUCKET_NAME" --region "$REGION" >/dev/null 2>&1; then
    echo "  bucket exists: $BUCKET_NAME"
  else
    aws s3api create-bucket --bucket "$BUCKET_NAME" --region "$REGION" \
      --create-bucket-configuration "LocationConstraint=$REGION" >/dev/null
    echo "  bucket created: $BUCKET_NAME"
  fi

  # The page is public by design; it holds no data. Public access stays blocked
  # for ACLs, and only the read policy below opens the bucket.
  aws s3api put-public-access-block --bucket "$BUCKET_NAME" --region "$REGION" \
    --public-access-block-configuration "BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=false,RestrictPublicBuckets=false" >/dev/null

  aws s3 website "s3://$BUCKET_NAME" --index-document index.html --error-document index.html --region "$REGION"

  POLICY=$(cat <<JSON
{
  "Version": "2012-10-17",
  "Statement": [{
    "Sid": "PublicReadForSiteFiles",
    "Effect": "Allow",
    "Principal": "*",
    "Action": "s3:GetObject",
    "Resource": "arn:aws:s3:::$BUCKET_NAME/*"
  }]
}
JSON
)
  echo "$POLICY" > "$ROOT/site-policy.json"
  aws s3api put-bucket-policy --bucket "$BUCKET_NAME" --region "$REGION" --policy "file://$ROOT/site-policy.json"
  rm -f "$ROOT/site-policy.json"

  cat > "$ROOT/frontend/config.js" <<CONFIG
window.CONTACT_FORM_CONFIG = {
  endpoint: "$API_ENDPOINT",
};
CONFIG

  aws s3 cp "$ROOT/frontend/contact.html" "s3://$BUCKET_NAME/index.html" --region "$REGION" \
    --content-type "text/html; charset=utf-8" --cache-control "no-cache" >/dev/null
  aws s3 cp "$ROOT/frontend/config.js" "s3://$BUCKET_NAME/config.js" --region "$REGION" \
    --content-type "application/javascript; charset=utf-8" --cache-control "no-cache" >/dev/null
  echo "  uploaded index.html and config.js"
  SITE_URL="http://$BUCKET_NAME.s3-website.$REGION.amazonaws.com"
else
  SITE_URL="not published"
fi

# ---------------------------------------------------------------- record ----
cat > "$ROOT/deployment-info.txt" <<INFO
API Gateway ID: $API_ID
API Endpoint: $API_ENDPOINT
Lambda Function: $FUNCTION_NAME
Role: $ROLE_NAME
Sender: $SES_SENDER
Recipient: $SES_RECIPIENT
Bucket: $BUCKET_NAME
Site URL: $SITE_URL
Region: $REGION
INFO

cat <<DONE

Deployment finished.

  Endpoint   $API_ENDPOINT
  Site       $SITE_URL
  Details    deployment-info.txt

Try it with:

  curl -sS -X POST "$API_ENDPOINT" \\
    -H "Content-Type: application/json" \\
    -d '{"name":"Test User","email":"$SES_SENDER","message":"Hello from the contact form"}'

To remove everything, run ./cleanup.sh from this directory.
DONE
