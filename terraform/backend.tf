# Remote backend configuration.
# Values are injected at 'terraform init' time by deploy.sh via -backend-config flags.
# This avoids hardcoding account-specific values in source control.
# The S3 bucket and DynamoDB table are pre-created by scripts/bootstrap.sh.
terraform {
  backend "s3" {}
}
