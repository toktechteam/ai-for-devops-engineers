#!/bin/bash
# ============================================================================
# Cleanup for setup_rca_product_infra.sh
# Run this in the SAME CloudShell environment (same region) that ran the
# setup script -- it reads ~/rca-product/resource-ids.env for the exact
# resource IDs to remove. Safe to re-run; AWS just errors "not found" on
# anything already gone, which this script tolerates.
# ============================================================================
set -e
export AWS_PAGER=""

if [ ! -f ~/rca-product/resource-ids.env ]; then
  echo "Can't find ~/rca-product/resource-ids.env -- are you in the same CloudShell"
  echo "environment and region that ran setup_rca_product_infra.sh?"
  exit 1
fi
source ~/rca-product/resource-ids.env
REGION=us-east-1

echo "=== Terminating EC2 instance ==="
aws ec2 terminate-instances --instance-ids $RCA_INSTANCE_ID --region $REGION || true
# BUG THIS FIXES: the EC2 instance's network interface stays attached to its
# security group until the instance reaches "terminated" (not just
# "shutting-down"), which can take well past the point the script reaches the
# security-group deletion step below. Waiting here, instead of firing-and-
# forgetting, is what lets that delete succeed on the first try.
echo "Waiting for the instance to fully terminate (its ENI has to detach before its security group can be deleted)..."
aws ec2 wait instance-terminated --instance-ids $RCA_INSTANCE_ID --region $REGION || true

echo "=== Deleting API Gateway ==="
aws apigateway delete-rest-api --rest-api-id $RCA_API_ID --region $REGION || true

echo "=== Deleting Lambda functions ==="
aws lambda delete-function --function-name opskart-rca-backend --region $REGION || true
aws lambda delete-function --function-name opskart-rca-authorizer --region $REGION || true

echo "=== Deleting VPC endpoint (this is the one that bills hourly -- confirm it's gone) ==="
aws ec2 delete-vpc-endpoints --vpc-endpoint-ids $RCA_VPCE_ID --region $REGION || true

# BUG THIS FIXES: the VPC endpoint's own ENI can take longer than a fixed sleep
# to detach, which made the security-group deletes below fail intermittently
# with DependencyViolation even though nothing was actually wrong -- they just
# ran too soon. Retrying for up to ~2 minutes instead of sleeping once for a
# fixed 20s absorbs that variability without needing a magic number.
delete_sg_with_retry() {
  local sg_id="$1"
  local attempt=1
  while [ $attempt -le 12 ]; do
    if aws ec2 delete-security-group --group-id "$sg_id" --region $REGION 2>/tmp/sg_delete_err; then
      echo "Deleted security group $sg_id"
      return 0
    fi
    if grep -q "DependencyViolation" /tmp/sg_delete_err; then
      echo "  $sg_id still has a dependent network interface (attempt $attempt/12) -- waiting 10s and retrying..."
      sleep 10
      attempt=$((attempt + 1))
    else
      echo "  $sg_id: $(cat /tmp/sg_delete_err)"
      return 0  # some other error (e.g. already gone) -- don't loop forever on it
    fi
  done
  echo "  WARNING: $sg_id still couldn't be deleted after ~2 minutes. Check for a lingering ENI with:"
  echo "    aws ec2 describe-network-interfaces --region $REGION --filters Name=group-id,Values=$sg_id"
  echo "  then re-run: aws ec2 delete-security-group --group-id $sg_id --region $REGION"
}

echo "=== Deleting security groups (retrying if a dependent ENI hasn't detached yet) ==="
delete_sg_with_retry "$RCA_EC2_SG_ID"
delete_sg_with_retry "$RCA_VPCE_SG_ID"
rm -f /tmp/sg_delete_err

echo "=== Emptying and deleting the runbook S3 bucket ==="
aws s3 rm s3://$RCA_RUNBOOK_BUCKET --recursive || true
aws s3 rb s3://$RCA_RUNBOOK_BUCKET || true

echo "=== Deleting IAM roles and instance profile ==="
aws iam remove-role-from-instance-profile --instance-profile-name opskart-rca-ec2-profile --role-name opskart-rca-ec2-role || true
aws iam delete-instance-profile --instance-profile-name opskart-rca-ec2-profile || true
aws iam detach-role-policy --role-name opskart-rca-ec2-role --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore || true
aws iam delete-role --role-name opskart-rca-ec2-role || true

aws iam delete-role-policy --role-name opskart-rca-backend-role --policy-name opskart-rca-backend-policy || true
aws iam detach-role-policy --role-name opskart-rca-backend-role --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role --role-name opskart-rca-backend-role || true

aws iam detach-role-policy --role-name opskart-rca-authorizer-role --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole || true
aws iam delete-role --role-name opskart-rca-authorizer-role || true

echo "=== Checking the Internet Gateway / route we touched ==="
if [ "$RCA_IGW_CREATED" == "true" ]; then
  echo "This script created IGW $RCA_IGW_ID itself (your VPC had none) -- detaching and deleting it."
  aws ec2 detach-internet-gateway --internet-gateway-id $RCA_IGW_ID --vpc-id $RCA_VPC_ID --region $REGION || true
  aws ec2 delete-internet-gateway --internet-gateway-id $RCA_IGW_ID --region $REGION || true
else
  echo "IGW $RCA_IGW_ID already existed before this setup ran -- leaving it alone (other things in your VPC may depend on it)."
fi
echo "Note: if a 0.0.0.0/0 route was added to route table $RCA_RTB_ID because it was"
echo "missing, it is intentionally left in place -- removing a VPC's internet route"
echo "automatically is too risky to do without knowing what else relies on it."

echo ""
echo "======================================================================"
echo " Cleanup done. Verify the VPC endpoint is actually gone (it's the"
echo " only thing here with an ongoing hourly cost):"
echo "   aws ec2 describe-vpc-endpoints --vpc-endpoint-ids $RCA_VPCE_ID --region $REGION"
echo " (should return an error, not a result)"
echo "======================================================================"
