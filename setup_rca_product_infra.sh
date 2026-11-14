#!/bin/bash
# ============================================================================
# DevOps + AI Series -- "SRE Log Reader / RCA Product" demo infra
# Run this top to bottom in CloudShell (us-east-1 default -- change REGION if needed).
# Builds: private REST API Gateway + Lambda authorizer + backend Lambda
#         (Ch04 Function URL + Ch05 guardrail logic, merged) + S3 runbook
#         bucket (Ch07 style) + EC2 running the UI/proxy server.
# Skips: ALB/ACM (needs a domain) -- this hits the EC2 public IP on :8080
#        directly, locked to your current IP. Add ALB later once you have a
#        domain for a real HTTPS cert.
# Cleanup block is at the very bottom -- keep this file, you'll want it.
# ============================================================================
set -e
export AWS_PAGER=""   # prevents CLI output from opening in `less` and silently pausing the script

REGION=us-east-1
ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
mkdir -p ~/rca-product
cd ~/rca-product

echo "=== Phase 0: network discovery ==="
VPC_ID=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text --region $REGION)
SUBNETS=($(aws ec2 describe-subnets --filters Name=vpc-id,Values=$VPC_ID --query 'Subnets[*].SubnetId' --output text --region $REGION))
SUBNET_A=${SUBNETS[0]}
SUBNET_B=${SUBNETS[1]}
echo "VPC: $VPC_ID | Subnets: $SUBNET_A $SUBNET_B"

echo "=== Phase 0.5: making sure the EC2 subnet can actually reach the internet ==="
# Some "default" VPCs are missing the 0.0.0.0/0 route on one or more subnets even
# though an Internet Gateway is attached -- this broke EC2 internet access (and
# therefore the whole app install) the first time this script was run. This phase
# detects and fixes that automatically so it never silently breaks again.
IGW_ID=$(aws ec2 describe-internet-gateways --filters "Name=attachment.vpc-id,Values=$VPC_ID" --query 'InternetGateways[0].InternetGatewayId' --output text --region $REGION)
IGW_CREATED=false
if [ "$IGW_ID" == "None" ] || [ -z "$IGW_ID" ]; then
  echo "No Internet Gateway attached to this VPC -- creating one"
  IGW_ID=$(aws ec2 create-internet-gateway --query 'InternetGateway.InternetGatewayId' --output text --region $REGION)
  aws ec2 attach-internet-gateway --internet-gateway-id $IGW_ID --vpc-id $VPC_ID --region $REGION
  IGW_CREATED=true
fi
echo "Internet Gateway: $IGW_ID"

RTB_ID=$(aws ec2 describe-route-tables --filters "Name=association.subnet-id,Values=$SUBNET_A" --query 'RouteTables[0].RouteTableId' --output text --region $REGION)
if [ "$RTB_ID" == "None" ] || [ -z "$RTB_ID" ]; then
  RTB_ID=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC_ID" "Name=association.main,Values=true" --query 'RouteTables[0].RouteTableId' --output text --region $REGION)
fi
echo "Route table for the EC2 subnet: $RTB_ID"

HAS_DEFAULT_ROUTE=$(aws ec2 describe-route-tables --route-table-ids $RTB_ID \
  --query "length(RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'])" --output text --region $REGION)
if [ "$HAS_DEFAULT_ROUTE" == "0" ]; then
  echo "No default route to the internet on this route table -- adding one now"
  aws ec2 create-route --route-table-id $RTB_ID --destination-cidr-block 0.0.0.0/0 --gateway-id $IGW_ID --region $REGION
  echo "Added: 0.0.0.0/0 -> $IGW_ID"
else
  echo "Default route to the internet already present -- good, nothing to fix"
fi

AUTHORIZER_TOKEN=$(openssl rand -hex 24)
echo "Generated AUTHORIZER_TOKEN (saved to ~/rca-product/secrets.env)"
echo "export AUTHORIZER_TOKEN=$AUTHORIZER_TOKEN" > ~/rca-product/secrets.env

# Reuse Chapter 5's guardrail if it's still around; otherwise leave blank
# (the backend Lambda skips the guardrail check cleanly if GUARDRAIL_ID is unset).
GUARDRAIL_ID=""
if [ -f ~/ch05/guardrail.env ]; then
  source ~/ch05/guardrail.env
  GUARDRAIL_ID=$GR_ID
  echo "Reusing Chapter 5 guardrail: $GUARDRAIL_ID"
else
  echo "No Chapter 5 guardrail found at ~/ch05/guardrail.env -- backend will run without secret-blocking until you set GUARDRAIL_ID on the Lambda."
fi

echo "=== Phase 1: S3 bucket for the runbook (Chapter 7 style) ==="
RUNBOOK_BUCKET="opskart-rca-runbook-${ACCOUNT_ID}-${REGION}"
aws s3 mb s3://$RUNBOOK_BUCKET --region $REGION || echo "(bucket may already exist, continuing)"

# BUG THIS FIXES: this used to only upload a runbook if ~/ch07/runbook.md
# already happened to exist in this CloudShell environment (left over from
# running Chapter 7 here before). On a fresh CloudShell -- which is every
# student's actual starting point -- nothing ever got uploaded, so the
# bucket stayed empty and grounding silently never worked, with no error
# until the request hit the missing-file crash this script's Lambda code
# already fixes separately. The demo should work the first time, on a
# brand new CloudShell, with zero prior chapters run. So: prefer the
# student's own ~/ch07/runbook.md if it's there (it's the one they built by
# hand and already know), but if it's not, generate the same standard
# 5-section runbook ourselves and upload that instead. Either way, grounding
# works out of the box.
if [ -f ~/ch07/runbook.md ]; then
  aws s3 cp ~/ch07/runbook.md s3://$RUNBOOK_BUCKET/runbook.md
  echo "Uploaded your Chapter 7 runbook.md"
else
  echo "No ~/ch07/runbook.md found -- generating the standard sample runbook so grounding works out of the box"
  mkdir -p ~/rca-product
  cat > ~/rca-product/runbook.md <<'RBEOF'
# Platform Runbook

## Pod CrashLoopBackOff
Symptom: `kubectl get pods` shows a pod cycling through CrashLoopBackOff. The pod starts, exits with a non-zero code, and Kubernetes restarts it on a backoff timer.
Diagnosis: run `kubectl logs <pod> --previous` to see the crash from the last attempt, not the current restart. Most causes are a missing environment variable, a failed health check before the app is ready, or an out-of-memory kill (check `kubectl describe pod <pod>` for `OOMKilled`).
Fix: correct the missing config or raise the memory limit in the deployment spec, then `kubectl rollout restart deployment/<name>`.
Escalate to: platform on-call if the same pod crash-loops after two fix attempts.

## Database Connection Pool Exhausted
Symptom: the application logs show `HikariPool-1 - Connection is not available, request timed out` or similar pool-timeout errors under load.
Diagnosis: check the current pool size against `max_connections` on the database (`SHOW max_connections;` on Postgres). A connection leak (connections opened but never closed) or a traffic spike past the pool's configured size are the two common causes.
Fix: for a leak, redeploy the last change that touched database code and roll back if the leak started there. For a capacity issue, raise the application's pool size and the database's `max_connections` together, never just one.
Escalate to: database on-call if `max_connections` is already near the database instance's hard limit.

## Disk Space Alert
Symptom: a CloudWatch alarm fires for disk utilization above 85% on an EC2 instance or an EBS-backed volume.
Diagnosis: run `df -h` to find the full mount, then `du -sh /var/log/* 2>/dev/null | sort -rh | head` to find what's consuming it. Application logs that were never rotated are the most common cause.
Fix: compress and archive old logs to S3, confirm `logrotate` is configured for the application's log directory, and resize the EBS volume if genuine data growth (not logs) is the cause.
Escalate to: nobody -- this is a routine fix unless the disk fills again within 24 hours of cleanup, which means the root cause wasn't found.

## SSL Certificate Expiry
Symptom: clients report `NET::ERR_CERT_DATE_INVALID` or similar, or a monitoring check for certificate expiry fires.
Diagnosis: run `echo | openssl s_client -connect <host>:443 2>/dev/null | openssl x509 -noout -dates` to see the exact expiry date. Check whether auto-renewal (ACM, Let's Encrypt, or similar) is configured and whether it actually ran.
Fix: if using ACM behind an ALB, confirm the certificate is attached to the listener, not just issued. If using a manual certificate, renew and redeploy it immediately; this is always urgent once a cert has expired.
Escalate to: security on-call if the certificate was supposed to auto-renew and did not -- that's a process failure worth a follow-up, not just a one-time fix.

## High API Latency
Symptom: p99 latency on an API endpoint climbs well above its normal baseline, with no corresponding traffic spike.
Diagnosis: check whether a downstream dependency (database, another internal service, a third-party API) is slow first -- most latency incidents are not the service itself. Compare current CPU and memory against baseline; a resource-starved instance is the second most common cause.
Fix: if a downstream dependency is slow, that team's runbook applies instead. If the service itself is resource-starved, scale out (more instances) before scaling up (bigger instances), since it's faster and reversible.
Escalate to: the owning team's on-call for the slow dependency, if one is identified.
RBEOF
  aws s3 cp ~/rca-product/runbook.md s3://$RUNBOOK_BUCKET/runbook.md
  echo "Uploaded the standard sample runbook.md"
fi

echo "=== Phase 2: security groups ==="
# BUG THIS FIXES: every resource below this point has a FIXED name
# (opskart-rca-*), and several AWS create-* calls fail outright on a
# duplicate name while others (the VPC endpoint, the API Gateway, the EC2
# instance further down) don't fail at all -- they silently create a SECOND
# copy, leaving the first one orphaned and still billing. Both are bad: a
# partial failure used to mean either "can't re-run at all" or "re-running
# quietly doubles your infrastructure." Every create step from here on
# checks for the existing resource by its fixed name first and reuses it,
# so re-running this script after any partial failure is actually safe.
EC2_SG_ID=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=opskart-rca-ec2-sg" "Name=vpc-id,Values=$VPC_ID" --query 'SecurityGroups[0].GroupId' --output text --region $REGION 2>/dev/null)
if [ "$EC2_SG_ID" == "None" ] || [ -z "$EC2_SG_ID" ]; then
  EC2_SG_ID=$(aws ec2 create-security-group --group-name opskart-rca-ec2-sg \
    --description "RCA demo EC2" --vpc-id $VPC_ID --query GroupId --output text --region $REGION)
  echo "Created EC2 security group: $EC2_SG_ID"
else
  echo "Reusing existing EC2 security group: $EC2_SG_ID"
fi

# BUG THIS FIXES: this script runs INSIDE CloudShell, which is itself a small
# AWS-managed VM with its own internet connection -- separate from the laptop
# you'll actually open the app's URL from. `curl https://checkip.amazonaws.com`
# run here returns CloudShell's own outbound IP (an AWS address), not your
# browser's. Locking port 8080 to that IP locks your own browser out. So we
# ask you directly, from the one place that's guaranteed to be right: a
# browser you're about to use to open the app.
CLOUDSHELL_IP="$(curl -s https://checkip.amazonaws.com)"
echo ""
echo "Open https://checkip.amazonaws.com in the SAME BROWSER you'll use to open"
echo "this app (not in CloudShell) and paste the IP it shows you below."
echo "(CloudShell's own outbound IP is $CLOUDSHELL_IP -- that is almost"
echo " certainly NOT your browser's IP, so don't just press Enter here.)"
read -p "Your browser's public IP: " BROWSER_IP
if [ -z "$BROWSER_IP" ]; then
  echo "No IP entered -- falling back to CloudShell's own IP ($CLOUDSHELL_IP)."
  echo "This will likely NOT match your browser; fix it later with:"
  echo "  aws ec2 authorize-security-group-ingress --group-id $EC2_SG_ID --protocol tcp --port 8080 --cidr <your-real-ip>/32 --region $REGION"
  BROWSER_IP="$CLOUDSHELL_IP"
fi
MY_IP="${BROWSER_IP}/32"
# authorize-security-group-ingress errors on a duplicate rule (e.g. if this
# IP was already authorized on a previous run) -- that's harmless, so we
# don't let it stop the script.
aws ec2 authorize-security-group-ingress --group-id $EC2_SG_ID --protocol tcp --port 8080 --cidr $MY_IP --region $REGION 2>&1 | grep -v "InvalidPermission.Duplicate" || true
echo "EC2 SG: $EC2_SG_ID (port 8080 open to $MY_IP)"

VPCE_SG_ID=$(aws ec2 describe-security-groups --filters "Name=group-name,Values=opskart-rca-vpce-sg" "Name=vpc-id,Values=$VPC_ID" --query 'SecurityGroups[0].GroupId' --output text --region $REGION 2>/dev/null)
if [ "$VPCE_SG_ID" == "None" ] || [ -z "$VPCE_SG_ID" ]; then
  VPCE_SG_ID=$(aws ec2 create-security-group --group-name opskart-rca-vpce-sg \
    --description "RCA demo VPC endpoint" --vpc-id $VPC_ID --query GroupId --output text --region $REGION)
  echo "Created VPC endpoint security group: $VPCE_SG_ID"
else
  echo "Reusing existing VPC endpoint security group: $VPCE_SG_ID"
fi
aws ec2 authorize-security-group-ingress --group-id $VPCE_SG_ID --protocol tcp --port 443 --source-group $EC2_SG_ID --region $REGION 2>&1 | grep -v "InvalidPermission.Duplicate" || true
echo "VPC endpoint SG: $VPCE_SG_ID (port 443 open to EC2 SG)"

echo "=== Phase 3: private VPC endpoint for execute-api ==="
# A VPC endpoint does NOT error on a "duplicate" -- re-running create-vpc-endpoint
# would silently spin up a second one, billing twice. Look for an existing
# one for this exact service in this VPC first.
VPCE_ID=$(aws ec2 describe-vpc-endpoints --filters "Name=vpc-id,Values=$VPC_ID" "Name=service-name,Values=com.amazonaws.$REGION.execute-api" "Name=vpc-endpoint-state,Values=available,pending" --query 'VpcEndpoints[0].VpcEndpointId' --output text --region $REGION 2>/dev/null)
if [ "$VPCE_ID" == "None" ] || [ -z "$VPCE_ID" ]; then
  VPCE_ID=$(aws ec2 create-vpc-endpoint \
    --vpc-id $VPC_ID \
    --service-name com.amazonaws.$REGION.execute-api \
    --vpc-endpoint-type Interface \
    --subnet-ids $SUBNET_A $SUBNET_B \
    --security-group-ids $VPCE_SG_ID \
    --query 'VpcEndpoint.VpcEndpointId' --output text --region $REGION)
  echo "Created VPC Endpoint: $VPCE_ID"
else
  echo "Reusing existing VPC Endpoint: $VPCE_ID"
fi
echo "Waiting for it to become available..."
for i in {1..15}; do
  STATE=$(aws ec2 describe-vpc-endpoints --vpc-endpoint-ids $VPCE_ID --query 'VpcEndpoints[0].State' --output text --region $REGION)
  echo "  state: $STATE"
  [ "$STATE" == "available" ] && break
  sleep 10
done

echo "=== Phase 4: IAM roles ==="
cat > lambda-trust-policy.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"lambda.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF

# create-role errors on a duplicate name, so check first and reuse if it's
# already there (attach-role-policy is naturally idempotent -- re-attaching
# an already-attached policy is a harmless no-op, no check needed for that).
if aws iam get-role --role-name opskart-rca-authorizer-role >/dev/null 2>&1; then
  echo "Reusing existing IAM role: opskart-rca-authorizer-role"
else
  aws iam create-role --role-name opskart-rca-authorizer-role --assume-role-policy-document file://lambda-trust-policy.json
fi
aws iam attach-role-policy --role-name opskart-rca-authorizer-role --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

if aws iam get-role --role-name opskart-rca-backend-role >/dev/null 2>&1; then
  echo "Reusing existing IAM role: opskart-rca-backend-role"
else
  aws iam create-role --role-name opskart-rca-backend-role --assume-role-policy-document file://lambda-trust-policy.json
fi
aws iam attach-role-policy --role-name opskart-rca-backend-role --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole

cat > backend-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [
    {"Effect":"Allow","Action":"bedrock:InvokeModel","Resource":[
      "arn:aws:bedrock:*::foundation-model/amazon.nova-micro-v1:0",
      "arn:aws:bedrock:$REGION:*:inference-profile/us.amazon.nova-micro-v1:0"
    ]},
    {"Effect":"Allow","Action":"bedrock:ApplyGuardrail","Resource":"arn:aws:bedrock:$REGION:$ACCOUNT_ID:guardrail/*"},
    {"Effect":"Allow","Action":"s3:GetObject","Resource":"arn:aws:s3:::$RUNBOOK_BUCKET/*"},
    {"Effect":"Allow","Action":"s3:ListBucket","Resource":"arn:aws:s3:::$RUNBOOK_BUCKET"}
  ]
}
EOF
aws iam put-role-policy --role-name opskart-rca-backend-role --policy-name opskart-rca-backend-policy --policy-document file://backend-policy.json

cat > ec2-trust-policy.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}
EOF
if aws iam get-role --role-name opskart-rca-ec2-role >/dev/null 2>&1; then
  echo "Reusing existing IAM role: opskart-rca-ec2-role"
else
  aws iam create-role --role-name opskart-rca-ec2-role --assume-role-policy-document file://ec2-trust-policy.json
fi
aws iam attach-role-policy --role-name opskart-rca-ec2-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore

if aws iam get-instance-profile --instance-profile-name opskart-rca-ec2-profile >/dev/null 2>&1; then
  echo "Reusing existing instance profile: opskart-rca-ec2-profile"
else
  aws iam create-instance-profile --instance-profile-name opskart-rca-ec2-profile
fi
# add-role-to-instance-profile errors if this exact role is already attached
# to it -- also harmless, so don't let it stop the script.
aws iam add-role-to-instance-profile --instance-profile-name opskart-rca-ec2-profile --role-name opskart-rca-ec2-role 2>&1 | grep -v "already been added" || true

echo "Waiting 15s for IAM propagation..."
sleep 15

echo "=== Phase 5: deploy the authorizer Lambda ==="
mkdir -p authorizer && cd authorizer
cat > lambda_authorizer.py <<'PYEOF'
import os

EXPECTED_TOKEN = os.environ.get("AUTHORIZER_TOKEN", "")


def lambda_handler(event, context):
    token = (event.get("authorizationToken") or "").replace("Bearer ", "").strip()
    method_arn = event["methodArn"]
    allowed = bool(EXPECTED_TOKEN) and token == EXPECTED_TOKEN
    effect = "Allow" if allowed else "Deny"

    return {
        "principalId": "ec2-bff",
        "policyDocument": {
            "Version": "2012-10-17",
            "Statement": [{
                "Action": "execute-api:Invoke",
                "Effect": effect,
                "Resource": method_arn,
            }],
        },
    }
PYEOF
zip -q authorizer.zip lambda_authorizer.py
AUTH_ROLE_ARN=$(aws iam get-role --role-name opskart-rca-authorizer-role --query Role.Arn --output text)
# create-function errors on a duplicate name -- if it's already there
# (a re-run), update its code and config in place instead of failing.
if aws lambda get-function --function-name opskart-rca-authorizer --region $REGION >/dev/null 2>&1; then
  echo "Function opskart-rca-authorizer already exists -- updating it instead of creating"
  aws lambda update-function-code --function-name opskart-rca-authorizer --zip-file fileb://authorizer.zip --region $REGION >/dev/null
  aws lambda wait function-updated --function-name opskart-rca-authorizer --region $REGION
  aws lambda update-function-configuration --function-name opskart-rca-authorizer \
    --environment "Variables={AUTHORIZER_TOKEN=$AUTHORIZER_TOKEN}" --region $REGION >/dev/null
else
  aws lambda create-function --function-name opskart-rca-authorizer \
    --runtime python3.13 --role $AUTH_ROLE_ARN \
    --handler lambda_authorizer.lambda_handler --zip-file fileb://authorizer.zip \
    --timeout 10 --memory-size 128 \
    --environment "Variables={AUTHORIZER_TOKEN=$AUTHORIZER_TOKEN}" --region $REGION
fi
cd ..

echo "=== Phase 6: deploy the backend Lambda (Ch04 + Ch05 + Ch07 grounding) ==="
mkdir -p backend && cd backend
cat > api_backend_lambda.py <<'PYEOF'
import json
import math
import os
import re
import boto3

REGION = os.environ.get("AWS_REGION", "us-east-1")
MODEL_ID = os.environ.get("MODEL_ID", "us.amazon.nova-micro-v1:0")
GUARDRAIL_ID = os.environ.get("GUARDRAIL_ID", "")
GUARDRAIL_VERSION = os.environ.get("GUARDRAIL_VERSION", "1")
RUNBOOK_BUCKET = os.environ.get("RUNBOOK_BUCKET", "")
RUNBOOK_KEY = os.environ.get("RUNBOOK_KEY", "runbook.md")
# Threshold on a weighted-overlap scale (0-1-ish), not a raw word-count ratio --
# see the IDF weighting below. 0.05 was fine when matching was unweighted; with
# real IDF weighting this is the right ballpark for "actually about the same topic".
MIN_SCORE = 0.22
# A single shared word is never enough evidence of a real topical match, however
# rare that word looks -- see MIN_OVERLAP_TOKENS below for why this matters.
MIN_OVERLAP_TOKENS = 2

bedrock = boto3.client("bedrock-runtime", region_name=REGION)
s3 = boto3.client("s3", region_name=REGION)

PII_PATTERNS = [
    ("EMAIL", re.compile(r"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}")),
    ("IP", re.compile(r"\b(?:\d{1,3}\.){3}\d{1,3}\b")),
    ("PHONE", re.compile(r"\+?\d{1,3}[-.\s]?\d{3}[-.\s]?\d{4}\b")),
]


def mask_pii(text):
    counts = {}
    for tag, pattern in PII_PATTERNS:
        text, n = pattern.subn(f"[{tag}]", text)
        if n:
            counts[tag] = n
    return text, counts


def check_for_secrets(text):
    if not GUARDRAIL_ID:
        return False, []
    resp = bedrock.apply_guardrail(
        guardrailIdentifier=GUARDRAIL_ID,
        guardrailVersion=GUARDRAIL_VERSION,
        source="INPUT",
        content=[{"text": {"text": text}}],
    )
    findings = []
    for assessment in resp.get("assessments", []):
        sip = assessment.get("sensitiveInformationPolicy", {})
        for entity in sip.get("piiEntities", []):
            findings.append((entity["type"], entity["action"]))
        for regex in sip.get("regexes", []):
            findings.append((regex["name"], regex["action"]))
    return resp["action"] == "GUARDRAIL_INTERVENED", findings


_runbook_sections = None  # cached across warm invocations
_runbook_idf = None


# BUG THIS SECTION ALSO FIXES: with only ~5 runbook sections, a plain function
# word ("with", "is", "for"...) can by sheer luck appear in just one section,
# which makes the IDF weighting above treat it as "distinctive" and give it a
# high score -- exactly like a real keyword. A query like "what is Inference
# Profiles?" then "matches" a runbook section it has nothing to do with, just
# because it happens to share one throwaway word with it. Two changes fix this:
# (1) strip common English function words before they ever enter the scoring,
# and (2) require at least MIN_OVERLAP_TOKENS *distinct* shared words, not just
# a high weighted score from a single lucky one (see MIN_OVERLAP_TOKENS above).
STOPWORDS = {
    "a", "an", "the", "is", "are", "was", "were", "be", "been", "being", "am",
    "to", "of", "in", "on", "at", "for", "with", "by", "from", "as", "into",
    "about", "over", "under", "and", "or", "but", "if", "then", "than", "so",
    "that", "this", "these", "those", "it", "its", "what", "which", "who",
    "whom", "how", "why", "when", "where", "do", "does", "did", "done", "can",
    "could", "should", "would", "will", "shall", "may", "might", "must", "i",
    "you", "he", "she", "we", "they", "them", "their", "our", "your", "my",
    "me", "him", "her", "not", "no", "yes", "up", "down", "out", "off",
    "again", "also", "just", "very", "more", "most", "have", "has", "had",
    "get", "gets", "got",
}


def _tokenize(text):
    return [
        t for t in re.findall(r"[a-z0-9]+", text.lower())
        if t not in STOPWORDS and len(t) > 2
    ]


def _load_runbook():
    global _runbook_sections
    if _runbook_sections is not None or not RUNBOOK_BUCKET:
        return _runbook_sections
    # BUG THIS FIXES: if RUNBOOK_BUCKET is set but runbook.md hasn't been
    # uploaded yet (or was deleted), get_object raised NoSuchKey straight out
    # of this function, which propagated all the way up and 500'd the whole
    # request -- a missing runbook broke the entire product, not just
    # grounding. Grounding is supposed to be optional: missing or unreadable
    # runbook should degrade to "not grounded", exactly like RUNBOOK_BUCKET
    # being unset does, never take down the request.
    try:
        obj = s3.get_object(Bucket=RUNBOOK_BUCKET, Key=RUNBOOK_KEY)
    except Exception as e:
        # Deliberately NOT cached as a permanent [] here (unlike a successful
        # load, which is cached below): if the runbook gets uploaded a minute
        # from now, the very next request on this same warm Lambda should
        # pick it up, instead of staying broken until a cold start.
        print(f"Could not load runbook from s3://{RUNBOOK_BUCKET}/{RUNBOOK_KEY}: {e}")
        return []
    raw = obj["Body"].read().decode("utf-8")
    sections, current_title, current_lines = [], None, []
    for line in raw.splitlines():
        if line.startswith("## "):
            if current_title:
                sections.append((current_title, "\n".join(current_lines)))
            current_title, current_lines = line[3:].strip(), []
        else:
            current_lines.append(line)
    if current_title:
        sections.append((current_title, "\n".join(current_lines)))
    _runbook_sections = sections
    return sections


def _get_idf():
    """Inverse document frequency per word, computed once across the runbook's
    own sections (the whole 'corpus' here is just those 5-ish sections -- no
    external data, still fully self-contained)."""
    global _runbook_idf
    if _runbook_idf is not None:
        return _runbook_idf
    sections = _load_runbook()
    if not sections:
        # Same reasoning as in _load_runbook(): don't permanently cache an
        # empty result here either, in case the runbook shows up moments
        # from now on this same warm Lambda. Only set _runbook_idf once we
        # actually have sections to compute it from.
        return {}
    n_docs = len(sections)
    doc_freq = {}
    for title, body in sections:
        for tok in set(_tokenize(title + " " + body)):
            doc_freq[tok] = doc_freq.get(tok, 0) + 1
    # smoothed idf, always positive: common-to-every-section words approach 1,
    # words unique to one section get a much higher weight
    _runbook_idf = {tok: math.log((n_docs + 1) / (df + 0.5)) + 1 for tok, df in doc_freq.items()}
    return _runbook_idf


def find_runbook_match(question_text):
    """Returns (section_title, section_body, score, overlap_count) or
    (None, None, 0.0, 0). score is an IDF-weighted overlap ratio, roughly 0-1:
    how much of the query's *distinctive* vocabulary is explained by this
    section. overlap_count is how many distinct words it actually shares with
    the query -- callers should require both a minimum score AND a minimum
    overlap_count (see MIN_OVERLAP_TOKENS), since score alone can be fooled by
    a single rare-looking word (see the STOPWORDS comment above)."""
    sections = _load_runbook()
    if not sections:
        return None, None, 0.0, 0

    idf = _get_idf()
    q_tokens = set(_tokenize(question_text))
    if not q_tokens:
        return None, None, 0.0, 0

    q_weight_total = sum(idf.get(t, 1.0) for t in q_tokens) or 1.0

    best = (None, None, 0.0, 0)
    for title, body in sections:
        doc_tokens = set(_tokenize(title + " " + body))
        if not doc_tokens:
            continue
        shared = q_tokens & doc_tokens
        if not shared:
            continue
        overlap_weight = sum(idf.get(t, 1.0) for t in shared)
        score = overlap_weight / q_weight_total
        if score > best[2]:
            best = (title, body, score, len(shared))
    return best


SYSTEM_PROMPT_BASE = """You are an SRE assistant helping a JUNIOR, on-call engineer who is actively
troubleshooting a live production issue from the log below. They need concrete
steps to run right now, not just a summary for later.

Respond in EXACTLY this format, nothing else:

Troubleshooting Steps:
1. <first concrete thing to check or run, specific to what's in this log -- name the
   actual service, host, port or command from the log, not generic advice>
2. <next concrete step>
3. <next concrete step>
(3 to 6 numbered steps total. Order them the way an on-call engineer would actually
work: fastest/cheapest checks first, escalation last. Never write vague advice like
"investigate further" or "check the logs" -- they're already looking at the log.)

RCA Summary:
Issue: <one line, what happened>
Root Cause: <one or two lines, the actual underlying cause>
Impact: <one line, what broke or who was affected>
Fix: <one or two lines, the immediate fix>
Prevention: <one or two lines, how to stop this recurring>

Do not add any headings, bullets, or commentary outside this exact structure.

No runbook section matched this log. Use standard SRE/DevOps troubleshooting
practice to answer anyway, based on what's actually in the log -- never say you
don't know, can't help, or need more information. Give your best concrete
answer every time."""

SYSTEM_PROMPT_GROUNDED = """You are an SRE assistant helping a JUNIOR, on-call engineer who is actively
troubleshooting a live production issue from the log below. They need concrete
steps to run right now, not just a summary for later.

Respond in EXACTLY this format, nothing else:

Troubleshooting Steps:
1. <first concrete thing to check or run, specific to what's in this log -- name the
   actual service, host, port or command from the log, not generic advice>
2. <next concrete step>
3. <next concrete step>
(3 to 6 numbered steps total. Order them the way an on-call engineer would actually
work: fastest/cheapest checks first, escalation last. Never write vague advice like
"investigate further" or "check the logs" -- they're already looking at the log.)

RCA Summary:
Issue: <one line, what happened>
Root Cause: <one or two lines, the actual underlying cause>
Impact: <one line, what broke or who was affected>
Fix: <one or two lines, the immediate fix>
Prevention: <one or two lines, how to stop this recurring>

Do not add any headings, bullets, or commentary outside this exact structure.

You have been given a matching section from the team's real runbook below.
Base both the troubleshooting steps and the RCA on that runbook section where it
genuinely applies -- use its actual fix guidance rather than generic advice. If,
having read it, the log doesn't really match what that section describes, ignore
the runbook section and answer from standard SRE practice instead -- still give a
full, confident answer in the exact format above, never a refusal."""


def lambda_handler(event, context):
    try:
        body = json.loads(event.get("body") or "{}")
        log_text = (body.get("log_text") or "").strip()
        if not log_text:
            return _resp(400, {"error": "log_text is required"})

        blocked, findings = check_for_secrets(log_text)
        if blocked:
            return _resp(200, {
                "blocked": True,
                "reason": "This log contains a secret or credential and was blocked before reaching the model.",
                "findings": [f[0] for f in findings],
            })

        safe_text, pii_counts = mask_pii(log_text)
        title, runbook_body, score, overlap_count = find_runbook_match(safe_text)
        grounded = score >= MIN_SCORE and overlap_count >= MIN_OVERLAP_TOKENS

        if grounded:
            system_prompt = SYSTEM_PROMPT_GROUNDED
            user_content = f"RUNBOOK SECTION: {title}\n{runbook_body}\n\nLOG:\n{safe_text[:4000]}"
        else:
            system_prompt = SYSTEM_PROMPT_BASE
            user_content = safe_text[:6000]

        result = bedrock.converse(
            modelId=MODEL_ID,
            system=[{"text": system_prompt}],
            messages=[{"role": "user", "content": [{"text": user_content}]}],
            inferenceConfig={"temperature": 0.2, "maxTokens": 650},
        )

        rca_text = result["output"]["message"]["content"][0]["text"]
        usage = result.get("usage", {})

        return _resp(200, {
            "blocked": False,
            "rca": rca_text,
            "pii_masked": pii_counts,
            "grounding": {"matched": grounded, "section": title if grounded else None, "score": round(score, 3)},
            "input_tokens": usage.get("inputTokens"),
            "output_tokens": usage.get("outputTokens"),
        })

    except Exception as e:
        return _resp(500, {"error": str(e)})


def _resp(status, payload):
    return {"statusCode": status, "headers": {"Content-Type": "application/json"}, "body": json.dumps(payload)}
PYEOF
zip -q backend.zip api_backend_lambda.py
BACKEND_ROLE_ARN=$(aws iam get-role --role-name opskart-rca-backend-role --query Role.Arn --output text)
if aws lambda get-function --function-name opskart-rca-backend --region $REGION >/dev/null 2>&1; then
  echo "Function opskart-rca-backend already exists -- updating it instead of creating"
  aws lambda update-function-code --function-name opskart-rca-backend --zip-file fileb://backend.zip --region $REGION >/dev/null
  aws lambda wait function-updated --function-name opskart-rca-backend --region $REGION
  aws lambda update-function-configuration --function-name opskart-rca-backend \
    --environment "Variables={GUARDRAIL_ID=$GUARDRAIL_ID,GUARDRAIL_VERSION=1,RUNBOOK_BUCKET=$RUNBOOK_BUCKET,RUNBOOK_KEY=runbook.md}" \
    --region $REGION >/dev/null
else
  aws lambda create-function --function-name opskart-rca-backend \
    --runtime python3.13 --role $BACKEND_ROLE_ARN \
    --handler api_backend_lambda.lambda_handler --zip-file fileb://backend.zip \
    --timeout 30 --memory-size 256 \
    --environment "Variables={GUARDRAIL_ID=$GUARDRAIL_ID,GUARDRAIL_VERSION=1,RUNBOOK_BUCKET=$RUNBOOK_BUCKET,RUNBOOK_KEY=runbook.md}" \
    --region $REGION
fi
cd ..

echo "=== Phase 7: private REST API Gateway ==="
# create-rest-api does NOT error on a duplicate name -- re-running this
# would silently create a second, orphaned API every time. Rather than
# hand-rolling idempotency across every resource/authorizer/method/
# integration below (five more places this could half-succeed), if an API
# with this name already exists we just delete it and rebuild it fresh --
# an API Gateway REST API is cheap and fast to recreate, so this is the
# simplest way to guarantee a clean, correct result every run.
EXISTING_API_ID=$(aws apigateway get-rest-apis --query "items[?name=='opskart-rca-api'].id | [0]" --output text --region $REGION 2>/dev/null)
if [ "$EXISTING_API_ID" != "None" ] && [ -n "$EXISTING_API_ID" ]; then
  echo "Found an existing opskart-rca-api ($EXISTING_API_ID) -- deleting it so we rebuild it cleanly"
  aws apigateway delete-rest-api --rest-api-id $EXISTING_API_ID --region $REGION
fi
API_ID=$(aws apigateway create-rest-api --name opskart-rca-api \
  --endpoint-configuration types=PRIVATE,vpcEndpointIds=$VPCE_ID \
  --query 'id' --output text --region $REGION)
echo "API ID: $API_ID"

cat > api-resource-policy.json <<EOF
{
  "Version": "2012-10-17",
  "Statement": [{
    "Effect": "Allow",
    "Principal": "*",
    "Action": "execute-api:Invoke",
    "Resource": "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*",
    "Condition": {"StringEquals": {"aws:sourceVpce": "$VPCE_ID"}}
  }]
}
EOF
POLICY_JSON=$(cat api-resource-policy.json)
aws apigateway update-rest-api --rest-api-id $API_ID --region $REGION \
  --patch-operations "$(jq -n --arg policy "$POLICY_JSON" '[{op:"replace",path:"/policy",value:$policy}]')"

ROOT_ID=$(aws apigateway get-resources --rest-api-id $API_ID --query 'items[0].id' --output text --region $REGION)
RCA_RESOURCE_ID=$(aws apigateway create-resource --rest-api-id $API_ID --parent-id $ROOT_ID --path-part rca --query 'id' --output text --region $REGION)

AUTH_LAMBDA_ARN=$(aws lambda get-function --function-name opskart-rca-authorizer --query 'Configuration.FunctionArn' --output text --region $REGION)
AUTHORIZER_ID=$(aws apigateway create-authorizer --rest-api-id $API_ID \
  --name opskart-rca-token-authorizer --type TOKEN \
  --authorizer-uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$AUTH_LAMBDA_ARN/invocations" \
  --identity-source method.request.header.Authorization \
  --authorizer-result-ttl-in-seconds 0 \
  --query 'id' --output text --region $REGION)

aws apigateway put-method --rest-api-id $API_ID --resource-id $RCA_RESOURCE_ID \
  --http-method POST --authorization-type CUSTOM --authorizer-id $AUTHORIZER_ID --region $REGION

BACKEND_LAMBDA_ARN=$(aws lambda get-function --function-name opskart-rca-backend --query 'Configuration.FunctionArn' --output text --region $REGION)
aws apigateway put-integration --rest-api-id $API_ID --resource-id $RCA_RESOURCE_ID --http-method POST \
  --type AWS_PROXY --integration-http-method POST \
  --uri "arn:aws:apigateway:$REGION:lambda:path/2015-03-31/functions/$BACKEND_LAMBDA_ARN/invocations" --region $REGION

# Since Phase 7 just rebuilt the API with a (possibly new) API_ID, a
# leftover permission statement from a previous run's API_ID under this
# same fixed statement-id would conflict. Remove it first (ignoring "not
# found" if there wasn't one) so add-permission always succeeds cleanly.
aws lambda remove-permission --function-name opskart-rca-backend --statement-id apigw-invoke --region $REGION 2>/dev/null || true
aws lambda add-permission --function-name opskart-rca-backend --statement-id apigw-invoke \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/*/POST/rca" --region $REGION

aws lambda remove-permission --function-name opskart-rca-authorizer --statement-id apigw-invoke-authorizer --region $REGION 2>/dev/null || true
aws lambda add-permission --function-name opskart-rca-authorizer --statement-id apigw-invoke-authorizer \
  --action lambda:InvokeFunction --principal apigateway.amazonaws.com \
  --source-arn "arn:aws:execute-api:$REGION:$ACCOUNT_ID:$API_ID/authorizers/$AUTHORIZER_ID" --region $REGION

aws apigateway create-deployment --rest-api-id $API_ID --stage-name prod --region $REGION

APIGW_ENDPOINT="https://${API_ID}-${VPCE_ID}.execute-api.${REGION}.amazonaws.com/prod/rca"
echo "Private API endpoint (only reachable from inside the VPC): $APIGW_ENDPOINT"

echo "=== Phase 8: EC2 instance running the UI + proxy server ==="
AMI_ID=$(aws ec2 describe-images --owners amazon \
  --filters "Name=name,Values=al2023-ami-*-x86_64" "Name=state,Values=available" \
  --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text --region $REGION)

cat > user-data.sh <<'USERDATA'
#!/bin/bash
set -e
dnf install -y python3-pip
pip3 install flask requests

mkdir -p /opt/rca-app/static
cat > /opt/rca-app/server.py <<'PYEOF'
import os
from flask import Flask, request, jsonify, send_from_directory

APIGW_ENDPOINT = os.environ["APIGW_ENDPOINT"]
AUTHORIZER_TOKEN = os.environ["AUTHORIZER_TOKEN"]

app = Flask(__name__, static_folder="static")


@app.route("/")
def index():
    return send_from_directory("static", "index.html")


@app.route("/api/rca", methods=["POST"])
def rca_proxy():
    import requests
    try:
        resp = requests.post(
            APIGW_ENDPOINT,
            json=request.get_json(force=True),
            headers={"Authorization": f"Bearer {AUTHORIZER_TOKEN}"},
            timeout=25,
        )
        return (resp.text, resp.status_code, {"Content-Type": "application/json"})
    except requests.RequestException as e:
        return jsonify({"error": f"upstream call failed: {e}"}), 502


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=8080)
PYEOF

cat > /opt/rca-app/static/index.html <<'HTMLEOF'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>SRE Log Reader — RCA Assistant</title>
<style>
  :root { --bg:#0b1220; --panel:#132032; --edge:#2dd4bf; --accent:#facc15; --text:#f1f5f9; --subtext:#94a3b8; --danger:#f87171; --good:#4ade80; }
  * { box-sizing: border-box; }
  body { margin:0; background:var(--bg); color:var(--text); font-family:-apple-system,Segoe UI,Roboto,sans-serif; padding:24px 16px 60px; }
  .wrap { max-width:780px; margin:0 auto; }
  h1 { font-size:1.5rem; margin-bottom:4px; }
  p.sub { color:var(--subtext); margin-top:0; font-size:0.95rem; }
  .card { background:var(--panel); border:1.5px solid var(--edge); border-radius:12px; padding:18px; margin-top:18px; }
  label { display:block; font-size:0.85rem; color:var(--subtext); margin-bottom:6px; }
  textarea { width:100%; min-height:160px; background:#0f1b2d; color:var(--text); border:1px solid #334155; border-radius:8px; padding:10px; font-family:ui-monospace,Menlo,monospace; font-size:0.85rem; resize:vertical; }
  input[type=file] { margin-top:10px; color:var(--subtext); font-size:0.85rem; }
  button { margin-top:14px; background:var(--accent); color:#111827; border:none; border-radius:8px; padding:10px 18px; font-weight:700; font-size:0.95rem; cursor:pointer; }
  button:disabled { opacity:0.6; cursor:not-allowed; }
  #status { color:var(--subtext); font-size:0.85rem; margin-top:10px; min-height:18px; }
  #result { white-space:pre-wrap; font-family:ui-monospace,Menlo,monospace; font-size:0.9rem; line-height:1.6; background:#0f1b2d; border:1px solid #334155; border-radius:8px; padding:14px; margin-top:10px; display:none; }
  #result.blocked { border-color:var(--danger); color:var(--danger); }
  .meta { display:flex; flex-wrap:wrap; gap:10px; margin-top:12px; }
  .pill { background:#0f1b2d; border:1px solid #334155; border-radius:999px; padding:5px 12px; font-size:0.78rem; color:var(--subtext); }
  .pill.grounded { border-color:var(--good); color:var(--good); }
  .pill.ungrounded { border-color:var(--accent); color:var(--accent); }
  .footer-note { color:var(--subtext); font-size:0.78rem; margin-top:24px; line-height:1.5; }
</style>
</head>
<body>
<div class="wrap">
  <h1>SRE Log Reader — RCA Assistant</h1>
  <p class="sub">Paste or upload a log. Get a 5&ndash;10 line RCA, grounded in the team runbook when there's a match.</p>
  <div class="card">
    <label>Log text</label>
    <textarea id="logText" placeholder="Paste a log snippet here..."></textarea>
    <input id="fileInput" type="file" accept=".log,.txt">
    <br>
    <button id="submitBtn">Get RCA</button>
    <div id="status"></div>
    <div id="meta" class="meta"></div>
    <pre id="result"></pre>
  </div>
  <div class="footer-note">
    This page only talks to this server, which proxies to the private backend over the VPC.
    Token counts are real numbers from Bedrock. "Grounded" means the answer matched a real
    runbook section (TF-IDF, no vector database).
  </div>
</div>
<script>
const fileInput = document.getElementById('fileInput');
const logText = document.getElementById('logText');
const submitBtn = document.getElementById('submitBtn');
const statusEl = document.getElementById('status');
const resultEl = document.getElementById('result');
const metaEl = document.getElementById('meta');

fileInput.addEventListener('change', () => {
  const file = fileInput.files[0];
  if (!file) return;
  const reader = new FileReader();
  reader.onload = (e) => { logText.value = e.target.result; };
  reader.readAsText(file);
});

function pill(text, cls) {
  const span = document.createElement('span');
  span.className = 'pill' + (cls ? ' ' + cls : '');
  span.textContent = text;
  return span;
}

submitBtn.addEventListener('click', async () => {
  const text = logText.value.trim();
  resultEl.style.display = 'none';
  resultEl.classList.remove('blocked');
  metaEl.innerHTML = '';
  if (!text) { statusEl.textContent = 'Paste or upload a log first.'; return; }
  submitBtn.disabled = true;
  statusEl.textContent = 'Calling the model...';
  try {
    const resp = await fetch('/api/rca', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ log_text: text }),
    });
    const data = await resp.json();
    statusEl.textContent = '';
    if (data.blocked) {
      resultEl.classList.add('blocked');
      resultEl.textContent = 'BLOCKED BY GUARDRAIL\n\n' + data.reason;
    } else if (data.error) {
      resultEl.classList.add('blocked');
      resultEl.textContent = 'Error: ' + data.error;
    } else {
      resultEl.textContent = data.rca;
      metaEl.appendChild(pill(`input tokens: ${data.input_tokens}`));
      metaEl.appendChild(pill(`output tokens: ${data.output_tokens}`));
      if (data.grounding && data.grounding.matched) {
        metaEl.appendChild(pill(`grounded: "${data.grounding.section}" (score ${data.grounding.score})`, 'grounded'));
      } else {
        metaEl.appendChild(pill('not grounded — general knowledge answer, verify manually', 'ungrounded'));
      }
      if (data.pii_masked && Object.keys(data.pii_masked).length) {
        const summary = Object.entries(data.pii_masked).map(([k, v]) => `${k}:${v}`).join(', ');
        metaEl.appendChild(pill(`PII masked — ${summary}`));
      }
    }
    resultEl.style.display = 'block';
  } catch (err) {
    statusEl.textContent = 'Request failed: ' + err.message;
  } finally {
    submitBtn.disabled = false;
  }
});
</script>
</body>
</html>
HTMLEOF

cat > /etc/systemd/system/rca-app.service <<'SVCEOF'
[Unit]
Description=RCA Demo App
After=network.target

[Service]
Environment=APIGW_ENDPOINT=__APIGW_ENDPOINT__
Environment=AUTHORIZER_TOKEN=__AUTHORIZER_TOKEN__
WorkingDirectory=/opt/rca-app
ExecStart=/usr/bin/python3 /opt/rca-app/server.py
Restart=always

[Install]
WantedBy=multi-user.target
SVCEOF

systemctl daemon-reload
systemctl enable rca-app
systemctl start rca-app
USERDATA

sed -i "s|__APIGW_ENDPOINT__|$APIGW_ENDPOINT|; s|__AUTHORIZER_TOKEN__|$AUTHORIZER_TOKEN|" user-data.sh

# run-instances does NOT error on a duplicate -- it would just launch a
# SECOND instance every re-run, leaving the old one running and billing.
# Unlike the other resources above, we can't just "reuse" an existing one
# here either: its user-data baked in the PREVIOUS run's API Gateway
# endpoint and authorizer token at boot time, and Phase 7 may have just
# rebuilt that API Gateway with a new ID -- an old instance would be
# silently pointed at a dead endpoint. So: terminate any existing
# opskart-rca-demo instance first, then launch a fresh one that boots
# with this run's current, correct configuration.
EXISTING_INSTANCE_IDS=$(aws ec2 describe-instances \
  --filters "Name=tag:Name,Values=opskart-rca-demo" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
  --query 'Reservations[].Instances[].InstanceId' --output text --region $REGION 2>/dev/null)
if [ -n "$EXISTING_INSTANCE_IDS" ]; then
  echo "Found an existing opskart-rca-demo instance ($EXISTING_INSTANCE_IDS) -- terminating it so we launch a fresh one with this run's config"
  aws ec2 terminate-instances --instance-ids $EXISTING_INSTANCE_IDS --region $REGION >/dev/null
  aws ec2 wait instance-terminated --instance-ids $EXISTING_INSTANCE_IDS --region $REGION
fi

INSTANCE_ID=$(aws ec2 run-instances \
  --image-id $AMI_ID --instance-type t3.micro \
  --iam-instance-profile Name=opskart-rca-ec2-profile \
  --security-group-ids $EC2_SG_ID --subnet-id $SUBNET_A \
  --associate-public-ip-address \
  --user-data file://user-data.sh \
  --tag-specifications 'ResourceType=instance,Tags=[{Key=Name,Value=opskart-rca-demo}]' \
  --query 'Instances[0].InstanceId' --output text --region $REGION)

echo "Instance: $INSTANCE_ID -- waiting for it to be running..."
aws ec2 wait instance-running --instance-ids $INSTANCE_ID --region $REGION
PUBLIC_IP=$(aws ec2 describe-instances --instance-ids $INSTANCE_ID --query 'Reservations[0].Instances[0].PublicIpAddress' --output text --region $REGION)

echo ""
echo "======================================================================"
echo " DONE. Give it ~60-90s after 'running' for the app to finish booting."
echo " Open: http://$PUBLIC_IP:8080"
echo " (only reachable from your current IP: $MY_IP)"
echo "======================================================================"

cat > ~/rca-product/resource-ids.env <<EOF
export RCA_API_ID=$API_ID
export RCA_VPCE_ID=$VPCE_ID
export RCA_EC2_SG_ID=$EC2_SG_ID
export RCA_VPCE_SG_ID=$VPCE_SG_ID
export RCA_INSTANCE_ID=$INSTANCE_ID
export RCA_RUNBOOK_BUCKET=$RUNBOOK_BUCKET
export RCA_VPC_ID=$VPC_ID
export RCA_SUBNET_ID=$SUBNET_A
export RCA_RTB_ID=$RTB_ID
export RCA_IGW_ID=$IGW_ID
export RCA_IGW_CREATED=$IGW_CREATED
EOF
echo "Saved resource IDs to ~/rca-product/resource-ids.env -- use cleanup_rca_product_infra.sh when you're done."

# ============================================================================
# CLEANUP: run cleanup_rca_product_infra.sh (shipped as its own file alongside
# this script) when you're done -- it reads ~/rca-product/resource-ids.env and
# removes everything this script created.
# ============================================================================
