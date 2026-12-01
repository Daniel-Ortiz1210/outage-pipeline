# CI identities for GitHub Actions, assumed through the OIDC provider with
# short-lived credentials (no AWS keys stored in GitHub):
#   op-ci-plan   pull requests of this repository: describe everything, read no data
#   op-ci-apply  jobs in this repository's GitHub environments dev/prod
#                (environments only deploy from main; prod needs a reviewer)
# Bootstrap and shared stay human-applied: CI deploys tenants only.

locals {
  oidc_host  = "token.actions.githubusercontent.com"
  state_arn  = aws_s3_bucket.state.arn
  data_s3    = ["raw", "curated", "athena-results", "audit"]
  data_paths = [for b in local.data_s3 : "arn:aws:s3:::op-*-${b}-${data.aws_caller_identity.current.account_id}/*"]
}

data "aws_iam_policy_document" "ci_trust" {
  for_each = {
    plan  = ["${var.github_oidc_sub_prefix}:pull_request"]
    apply = ["${var.github_oidc_sub_prefix}:environment:dev", "${var.github_oidc_sub_prefix}:environment:prod"]
  }
  statement {
    actions = ["sts:AssumeRoleWithWebIdentity"]
    principals {
      type        = "Federated"
      identifiers = [aws_iam_openid_connect_provider.github.arn]
    }
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:aud"
      values   = ["sts.amazonaws.com"]
    }
    # The token's subject names the repository (by immutable owner and repo ids)
    # and the trigger. Exact match, no wildcard: no other repo, branch or fork,
    # and no re-created repo with the same name, can assume these roles.
    condition {
      test     = "StringEquals"
      variable = "${local.oidc_host}:sub"
      values   = each.value
    }
  }
}

resource "aws_iam_role" "ci" {
  for_each             = data.aws_iam_policy_document.ci_trust
  name                 = "op-ci-${each.key}"
  description          = each.key == "plan" ? "GitHub Actions: terraform plan on pull requests (read-only, no data)" : "GitHub Actions: terraform apply from the dev/prod environments"
  assume_role_policy   = each.value.json
  max_session_duration = 3600
}

# ------------------------------------------------------------------ plan
resource "aws_iam_role_policy_attachment" "ci_plan_readonly" {
  role       = aws_iam_role.ci["plan"].name
  policy_arn = "arn:aws:iam::aws:policy/ReadOnlyAccess" # describe every resource type terraform refreshes
}

data "aws_iam_policy_document" "ci_plan" {
  statement {
    sid       = "StateLockOnly" # plan takes the S3 lock; it never writes state
    actions   = ["s3:PutObject", "s3:DeleteObject"]
    resources = ["${local.state_arn}/*.tflock"]
  }
  # ReadOnlyAccess also covers the data plane. A plan needs none of it.
  statement {
    sid       = "DenyDataPlane"
    effect    = "Deny"
    actions   = ["s3:GetObject", "s3:GetObjectVersion"]
    resources = concat(local.data_paths, ["arn:aws:s3:::op-account-cloudtrail-*/*"])
  }
  statement {
    sid    = "DenyDataReads"
    effect = "Deny"
    actions = [
      "secretsmanager:GetSecretValue", "athena:GetQueryResults",
      "logs:GetLogEvents", "logs:FilterLogEvents", "logs:StartQuery", "sqs:ReceiveMessage",
    ]
    resources = ["*"] # Deny: applies everywhere, whatever else is attached
  }
  # No decryption, except through Lambda: GetFunction returns a function's
  # environment variables (encrypted with aws/lambda) only to callers that can
  # decrypt them via the Lambda service. Without this the plan sees them as
  # missing and proposes to re-add them. They hold no secrets (names and ARNs).
  statement {
    sid       = "DenyDecryptExceptLambdaConfig"
    effect    = "Deny"
    actions   = ["kms:Decrypt"]
    resources = ["*"]
    condition {
      test     = "StringNotEquals"
      variable = "kms:ViaService"
      values   = ["lambda.${var.region}.amazonaws.com"]
    }
  }
}

resource "aws_iam_role_policy" "ci_plan" {
  name   = "plan-guardrails"
  role   = aws_iam_role.ci["plan"].id
  policy = data.aws_iam_policy_document.ci_plan.json
}

# ----------------------------------------------------------------- apply
# Terraform creates IAM roles and policies in every resource family of the
# tenant module, so a hand-written allow-list would mirror the whole module and
# break on every change. Instead: admin, reachable only from protected
# environments, with explicit Denies on what CI must never do.
resource "aws_iam_role_policy_attachment" "ci_apply_admin" {
  #checkov:skip=CKV_AWS_274:Deploy role for Terraform; scoped by its trust policy (this repo's dev/prod environments, main only, prod reviewer) and the explicit Denies below.
  role       = aws_iam_role.ci["apply"].name
  policy_arn = "arn:aws:iam::aws:policy/AdministratorAccess"
}

data "aws_iam_policy_document" "ci_apply" {
  statement {
    sid       = "NeverTouchTheEiaKeyValue" # loaded out of band, never by CI
    effect    = "Deny"
    actions   = ["secretsmanager:GetSecretValue", "secretsmanager:PutSecretValue"]
    resources = ["*"]
  }
  statement {
    sid    = "NoLongLivedCredentials"
    effect = "Deny"
    actions = [
      "iam:CreateUser", "iam:CreateAccessKey", "iam:CreateLoginProfile",
      "iam:UpdateLoginProfile", "iam:CreateServiceSpecificCredential",
    ]
    resources = ["*"]
  }
  statement {
    sid       = "CannotChangeItsOwnTrustOrTheBootstrap"
    effect    = "Deny"
    actions   = ["iam:*"]
    resources = [for r in aws_iam_role.ci : r.arn]
  }
  statement {
    sid       = "CannotRemoveTheOidcProvider"
    effect    = "Deny"
    actions   = ["iam:DeleteOpenIDConnectProvider", "iam:UpdateOpenIDConnectProviderThumbprint", "iam:RemoveClientIDFromOpenIDConnectProvider"]
    resources = [aws_iam_openid_connect_provider.github.arn]
  }
  statement {
    sid       = "StateBucketIsNotCiManaged"
    effect    = "Deny"
    actions   = ["s3:DeleteBucket", "s3:PutBucketPolicy", "s3:DeleteBucketPolicy", "s3:PutBucketVersioning", "s3:PutLifecycleConfiguration", "s3:PutBucketAcl"]
    resources = [local.state_arn]
  }
  statement {
    sid       = "AccountTrailStaysOn"
    effect    = "Deny"
    actions   = ["cloudtrail:StopLogging", "cloudtrail:DeleteTrail", "cloudtrail:UpdateTrail", "cloudtrail:PutEventSelectors"]
    resources = ["arn:aws:cloudtrail:*:${data.aws_caller_identity.current.account_id}:trail/op-account-management"]
  }
  statement {
    sid       = "NoAccountLevelChanges"
    effect    = "Deny"
    actions   = ["organizations:*", "account:*", "s3:PutAccountPublicAccessBlock"]
    resources = ["*"]
  }
}

resource "aws_iam_role_policy" "ci_apply" {
  name   = "apply-guardrails"
  role   = aws_iam_role.ci["apply"].id
  policy = data.aws_iam_policy_document.ci_apply.json
}
