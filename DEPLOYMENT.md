# Deployment guide

How to deploy Bedrock Spend Controls in a personal account (demo) and in a
shared or production account. Reference material lives in `docs/`:
[configuration keys](docs/configuration.md), [quotas](docs/quotas.md),
[pricing](docs/pricing.md), [operations](docs/operations.md),
[admin API](docs/admin-api.md), and the
[application integration guide](docs/integration.md).

## Decisions before deployment

| Decision | Demo / personal account (`config/demo.json`) | Production / shared account (`config/production.json`) |
|---|---|---|
| Quota identity | JWT `sub` | Stable user, tenant, team, or project claim (`jwt_user_claim`) |
| IdP | Stack-created Cognito user pool | Your OIDC issuer |
| Enforcement | Lease + revocation + emergency stop, always on | Same layers |
| Permission lease default | 60 s (runtime dial) | 300 s; tune per incident with `PUT /admin/enforcement` |
| STS credential lifetime | 3600 s | 900 s (900 to 3600; the broker role-chains, so sessions above one hour are rejected) |
| Refresh overlap / jitter | 40 s / 5 s | 10 s / 5 s |
| Runtime models | `*` for exploration | Exact model and inference-profile ARNs; exclude models used through unmetered APIs |
| Invocation logging | Stack managed (`manage_invocation_logging: true`) | Reuse the centrally managed log group (`false` + `invocation_log_group_name`) |
| Auto-provisioning | Enabled | Disabled |
| Function URL callers | Account default: any principal in the account whose own IAM policy allows `lambda:InvokeFunctionUrl` and `lambda:InvokeFunction` (via Function URL) on the broker | Explicit backend and admin role ARNs in `invoker_principal_arns` (granted by the Function URL's resource policy; nothing to add to their own policies) |
| Usage retention | 35 days | 90 days (policy-defined, at least 31) |
| DynamoDB on delete | `DESTROY` | `RETAIN` |
| Alerts | Personal email | Operations topic or distribution list |
| Admin console | Hosted, Cognito group `quota-admins` | `admin_ui: true` with `admin_ui_client_id` against your IdP, or not hosted |
| Direct Bedrock access | Demo deny policy optional | SCP, permissions boundary, or `DenyDirectBedrockPolicyArn` required |
| Price fallback | Shipped default | Reviewed against the most expensive allowed model |
| Installation | `install.sh` or the console-uploaded installer template ([installer reference](docs/installer.md)) | `setup.py` wizard, then `install.sh --config` or your own pipeline |

The architectural decision to accept is the enforcement guarantee: the
sample does not inspect inference requests. Every credential carries an
immutable permission-lease deadline, the revocation layer cuts blocked
identities' sessions after IAM propagation, and already-authorized streams
may finish. Overspend is bounded by `metering lag + min(lease remainder,
deny propagation)`; measure it in your account before relying on a number
([qualification/QUALIFICATION.md](qualification/QUALIFICATION.md)).

## Request flow

1. The application obtains a JWT from Cognito or your IdP.
2. An allowed AWS principal SigV4-signs `POST /v1/credentials` to the
   broker's `AWS_IAM` Function URL with the JWT in `X-Quota-User-Token`.
3. The broker verifies issuer, audience, signature, expiry, and the identity
   claim.
4. DynamoDB provides status, limits, and current usage for every enabled
   period.
5. The broker reserves one logical lease, assumes `BedrockUserRole` with the
   subject as `SourceIdentity`, and embeds the permission-lease deadline
   (60, 300, or 900 s) in the session policy. STS keys last
   `vended_ttl_seconds`; Bedrock permission ends at the deadline.
6. The application's credential provider caches the keys for all Runtime
   calls and renews once per lease, not once per inference.
7. The application calls `bedrock-runtime` directly.
8. Bedrock writes model invocation logs to CloudWatch Logs; a subscription
   invokes the usage processor.
9. The processor deduplicates by `requestId`, prices every dimension,
   updates the daily and per-model ledgers, emits metrics, warns, and blocks.
10. A blocked subject cannot obtain another lease; the revocation layer
    denies its in-flight sessions after IAM propagation.

## Demo / personal account

> **`install.sh` performs steps 1–7 below; the manual steps remain for
> reference.** From CloudShell or a terminal:
>
> ```bash
> curl -fsSL https://raw.githubusercontent.com/aws-samples/sample-bedrock-spend-controls/main/install.sh \
>   | bash -s -- --alert-email you@example.com --acknowledge-logging-overwrite
> ```
>
> or, from a checkout, `./install.sh --alert-email you@example.com
> --acknowledge-logging-overwrite`. Without a terminal at all, the
> installer template described in the [README](README.md#try-it-about-25-minutes-demo-account)
> runs the same script from CodeBuild. Flags, phases, and troubleshooting:
> [docs/installer.md](docs/installer.md).

### 0. Preflight

`tools/preflight` runs read-only checks that the deploy will succeed in this
account and Region, using the CDK app's own configuration validator so the
checks and `cdk synth` never disagree. `install.sh` runs it first; run it by
hand from the repository root with the CDK Python environment:

```bash
cd sample-bedrock-spend-controls
python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
.venv/bin/python -m tools.preflight --config cdk/config/demo.json \
  --profile "$AWS_PROFILE" --region "$AWS_REGION" --set alert_email=you@example.com
```

Twelve checks, each `PASS`, `WARN`, `FAIL`, or `SKIP` with a `fix` line:
`toolchain` (Node.js 20+, npm, Python 3.12+, AWS CLI v2, git),
`credentials` (who deploys, into which account and Region; an opt-in Region
the account has not enabled is named here), `bootstrap` (`CDKToolkit`
present and recent), `bedrock_model_access` (every allowed and workload
model enabled, inference profiles expanded to their foundation models),
`invocation_logging` (who owns the Region's logging setting),
`lambda_concurrency` (room for the five reserved executions), `oidc_issuer`
(your issuer's discovery and JWKS; skipped with demo Cognito),
`invoker_principals` (the listed ARNs exist), `scp_bypass` (with
`--app-role-arn`: an application role is denied `bedrock:InvokeModel`),
`quotas_cost` (the monthly estimate), `region_support` (Bedrock, the Lambda
Web Adapter layer, Cognito, CloudFront), and `admin_ui_build`
(`admin-ui/dist` exists). Exit status 0 means no check failed (warnings
allowed), 1 at least one failed, 2 a usage or configuration error; `--json`
prints the report for scripts.

The installer renders the same table followed by an `Installer verdict:
OK|FAIL` line. A missing bootstrap or an unbuilt console does not fail the
verdict (`handled by the next phases`): `install.sh` bootstraps and builds
the console itself. Every call the checks make is read-only
(`sts:GetCallerIdentity`, `cloudformation:DescribeStacks`,
`ssm:GetParameter`, `bedrock:GetFoundationModelAvailability`,
`bedrock:GetInferenceProfile`,
`bedrock:GetModelInvocationLoggingConfiguration`, `logs:DescribeLogGroups`,
`logs:FilterLogEvents`, `lambda:GetAccountSettings`,
`lambda:GetLayerVersion`, `iam:GetRole`, `iam:GetUser`,
`iam:SimulatePrincipalPolicy`), so a read-only role can run them; a denied
call is a warning naming the action, not a failure. The check-by-check
reference is in [docs/installer.md](docs/installer.md#toolspreflight).

### 1. Prerequisites

- AWS CLI with an authorized profile and Bedrock model access in the Region.
- Node.js and npm.
- Python 3.12 or later with `pip3` (the project virtualenv's is preferred).
  No container runtime is required; Docker or Finch is used only as a
  fallback if host bundling fails (`CDK_DOCKER=finch` for Finch).

```bash
git clone https://github.com/aws-samples/sample-bedrock-spend-controls.git
cd sample-bedrock-spend-controls

export AWS_PROFILE=your-profile
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=$AWS_REGION
export ALERT_EMAIL=you@example.com

aws sso login --profile "$AWS_PROFILE"   # omit for non-SSO credentials
aws sts get-caller-identity
```

### 2. Build dependencies

```bash
cd admin-ui
npm ci
npm run build

cd ../cdk
python3 -m venv .venv
.venv/bin/python -m pip install --upgrade pip
.venv/bin/pip install -r requirements.txt
npm ci
```

### 3. Bootstrap, synthesize, and deploy

```bash
npx cdk bootstrap

npx cdk synth \
  -c deployment_config=config/demo.json \
  -c alert_email="$ALERT_EMAIL"

npx cdk deploy \
  -c deployment_config=config/demo.json \
  -c alert_email="$ALERT_EMAIL"
```

`manage_invocation_logging: true` overwrites the Region's model invocation
logging configuration ([ownership](docs/configuration.md#invocation-logging-ownership)).
Confirm the SNS subscription from the email AWS sends; until then warnings
and block notifications are not delivered.

#### Retrying a failed first deploy

A first `cdk deploy` that fails leaves two things behind. The stack sits in
`ROLLBACK_COMPLETE`, which CloudFormation cannot update: delete it before
deploying again (`aws cloudformation delete-stack --stack-name
BedrockSpendControls`, then `aws cloudformation wait stack-delete-complete
--stack-name BedrockSpendControls`). And the stack retains its invocation
log group `/bedrock/spend-controls/model-invocations` on rollback as on
delete, so the next create fails with "already exists" until the group is
deleted (`aws logs delete-log-group --log-group-name
/bedrock/spend-controls/model-invocations`) or handed to the new stack with
`manage_invocation_logging: false` and `invocation_log_group_name`.
`install.sh` detects both states in its deploy phase and repairs them after
asking (`--yes` answers for you).

### 4. Read outputs

```bash
export STACK_NAME=BedrockSpendControls

export BROKER_API_URL=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
  --query "Stacks[0].Outputs[?OutputKey=='BrokerApiUrl'].OutputValue | [0]" --output text)
# The Function URL output ends with "/"; strip it so "$BROKER_API_URL/admin/..."
# does not become "//admin/..." (the broker answers 404 to the double slash).
export BROKER_API_URL=${BROKER_API_URL%/}

export ADMIN_KEY=$(aws secretsmanager get-secret-value \
  --secret-id "$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
      --query "Stacks[0].Outputs[?OutputKey=='AdminKeySecretArn'].OutputValue | [0]" --output text)" \
  --query SecretString --output text)
```

Other outputs you will use: `AdminUiUrl`, `AdminUsername` (with
`admin_email`, step 5), `DemoUserPoolId`, `DemoUserPoolClientId` (end-user
tokens for `/v1/credentials`), `DemoConsoleClientId` (the console's
sign-in client; its tokens work on `/admin/*` only), `AdminIdentityPoolId`, `BedrockUserRoleArn`, `DenyDirectBedrockPolicyArn`,
`EmergencyDenyPolicyArn`, `EmergencyKeySecretArn`, `AlertTopicArn`,
`UsersTableName`, `UsageTableName`, `BrokerApiRoleArn`,
`InvocationLogGroup`, `ModelPricesParameterName` (the SSM parameter holding
the resolved price table, refreshed daily), `ModelPriceSnapshot` (a one-line
digest of the form `ssm:<parameter name> sha256:<digest> models=<count>
unresolved=<n>`, where `unresolved` counts the catalog models this Region
does not price, see [pricing.md](docs/pricing.md#models-the-region-does-not-price);
read the full table with `aws ssm get-parameter --name
<ModelPricesParameterName>`; the value is `gz1:` followed by base64-encoded
gzip of the JSON, see [pricing.md](docs/pricing.md#where-prices-come-from)),
and `ModelFallbackPrice`.

### 5. Configure the demo administrator

`config/demo.json` hosts the console, creates the Cognito group
`quota-admins`, and authorizes that group (`admin_jwt_claim:
cognito:groups`).

```bash
export USER_POOL_ID=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
  --query "Stacks[0].Outputs[?OutputKey=='DemoUserPoolId'].OutputValue | [0]" --output text)
```

**With `admin_email`** (`-c admin_email=you@example.com` on `cdk synth` and
`cdk deploy`, `--admin-email` in `install.sh`, `AdminEmail` in the console installer
installer, or the key in the deployment file) the stack creates the
administrator itself: the Cognito user `quota-admin` with that address,
added to the `admin_jwt_value` group. Cognito emails the temporary password
from `no-reply@verificationemail.com`; the first sign-in replaces it, and
the password never passes through the CLI, the template, or the logs. The
`AdminUsername` output names the user. The key is accepted only with
`admin_ui: true`, the stack-created Cognito pool (empty `jwt_issuer`), and
`admin_jwt_claim: cognito:groups` ([configuration.md](docs/configuration.md#keys));
the user is kept when the stack is deleted. Because the username is fixed,
changing `admin_email` later and redeploying leaves the existing user and
its address alone. To move the administrator to a new address, update it
and, while the first sign-in is still pending, re-send the invitation:

```bash
aws cognito-idp admin-update-user-attributes --user-pool-id "$USER_POOL_ID" --username quota-admin \
  --user-attributes Name=email,Value=new-admin@example.com Name=email_verified,Value=true
aws cognito-idp admin-create-user --user-pool-id "$USER_POOL_ID" --username quota-admin \
  --message-action RESEND
```

(or delete the user and redeploy).

**Without `admin_email`**, create an administrator and add it to the group:

```bash
aws cognito-idp admin-create-user --user-pool-id "$USER_POOL_ID" --username quota-admin \
  --user-attributes Name=email,Value=admin@example.com Name=email_verified,Value=true \
  --message-action SUPPRESS
aws cognito-idp admin-set-user-password --user-pool-id "$USER_POOL_ID" --username quota-admin \
  --password 'Demo-only-Change-Me-42!' --permanent
aws cognito-idp admin-add-user-to-group --user-pool-id "$USER_POOL_ID" --username quota-admin \
  --group-name quota-admins
```

Open the `AdminUiUrl` output and sign in as `quota-admin`. The browser runs
an authorization-code + PKCE flow against Cognito managed login and exchanges
the ID token at the Identity Pool for SigV4 credentials. The deployment
writes `config.js` with public identifiers only (broker URL, Region, issuer,
client ID, Identity Pool ID, scopes); it contains no secrets.

### 6. Administrative smoke test

The client library and the admin CLI have their own pinned dependencies
(`examples/requirements.txt`: `boto3`, `botocore`, `httpx`). Install them in
a separate virtualenv at the repository root. `ADMIN_KEY` is already
exported from step 4; the CLI reads it from the environment (`--admin-key`
still works but warns, because it puts the key in your shell history).

```bash
cd ..   # back to the repository root
python3 -m venv .venv-examples
.venv-examples/bin/pip install -r examples/requirements.txt

.venv-examples/bin/python examples/sigv4_gateway.py \
  --gateway-url "$BROKER_API_URL" --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  create-user demo-user \
  --daily-usd 2 --daily-input-tokens 1000000 --daily-output-tokens 200000 \
  --weekly-usd 10 --weekly-input-tokens 5000000 --weekly-output-tokens 1000000

.venv-examples/bin/python examples/sigv4_gateway.py \
  --gateway-url "$BROKER_API_URL" --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  list-users
```

Rerunning the same create returns `409 user_already_exists` and changes
nothing. In the console, check the Overview, Users, Operations, and Audit
tabs, the per-model usage charts, the live-lease timeline, the Unlimited
confirmation and required reasons in the limits editor, and the detail
drawer's Usage and Changes views. In a dedicated sandbox, also exercise a
lease-dial change and one complete emergency activate/recover cycle with the
break-glass key ([operations.md](docs/operations.md#emergency-stop)).

### 7. Runtime smoke test

The runtime path needs a JWT for a **quota user**, which is a different
Cognito user from `quota-admin` (the administrator authorizes console
access; the quota user is the subject being metered). Create one and obtain
an ID token from the secretless app client:

```bash
aws cognito-idp admin-create-user --user-pool-id "$USER_POOL_ID" --username quota-user \
  --user-attributes Name=email,Value=user@example.com Name=email_verified,Value=true \
  --message-action SUPPRESS
aws cognito-idp admin-set-user-password --user-pool-id "$USER_POOL_ID" --username quota-user \
  --password 'Demo-only-Change-Me-43!' --permanent

export CLIENT_ID=$(aws cloudformation describe-stacks --stack-name "$STACK_NAME" \
  --query "Stacks[0].Outputs[?OutputKey=='DemoUserPoolClientId'].OutputValue | [0]" --output text)
export USER_JWT=$(aws cognito-idp initiate-auth --client-id "$CLIENT_ID" \
  --auth-flow USER_PASSWORD_AUTH \
  --auth-parameters USERNAME=quota-user,PASSWORD='Demo-only-Change-Me-43!' \
  --query AuthenticationResult.IdToken --output text)
```

With `auto_provision_users: true` the first vend creates the user's row with
`default_limits`. Run the path an application would use: the credential
provider from `examples/refreshable_bedrock.py` vends credentials from the
broker and hands them to an ordinary boto3 client.

```bash
export GATEWAY_URL="$BROKER_API_URL"

.venv-examples/bin/python - <<'PY'
import os, sys
sys.path.insert(0, "examples")
from refreshable_bedrock import QuotaBrokerCredentialProvider

provider = QuotaBrokerCredentialProvider(
    os.environ["GATEWAY_URL"], os.environ["USER_JWT"],
    region=os.environ.get("AWS_REGION", "us-east-1"),
)
runtime = provider.bedrock_client()
response = runtime.converse(
    modelId="openai.gpt-oss-20b-1:0",
    messages=[{"role": "user", "content": [{"text": "Reply with exactly: runtime quota smoke"}]}],
)
print(response["output"]["message"]["content"][0]["text"])
print("usage:", response["usage"])
PY
```

The vend happens on the first signed request; the inference goes directly to
`bedrock-runtime`. A blocked or over-budget user fails here with a typed
`BrokerCredentialError` subclass (`UserBlockedError`, `QuotaExceededError`)
instead of reaching Bedrock. Allow one to two minutes for invocation-log
delivery, then read the ledger. `USER_ID` is the quota user's `sub`:

```bash
export USER_ID=$(aws cognito-idp admin-get-user --user-pool-id "$USER_POOL_ID" --username quota-user \
  --query "UserAttributes[?Name=='sub'].Value | [0]" --output text)

.venv-examples/bin/python examples/sigv4_gateway.py \
  --gateway-url "$BROKER_API_URL" --profile "$AWS_PROFILE" --region "$AWS_REGION" \
  get-usage "$USER_ID" --period daily
```

The row should show one request with the token counts the `Converse`
response reported. To exercise enforcement end to end: set the user's daily
token limits to current usage plus one (`update-user`), repeat the call and
confirm the vend is refused with `429 quota_exceeded`, then raise the limits
and confirm vending recovers. Each step appears in the console's audit views.

The pattern for a backend serving many users (`BedrockSpendControls`, one
client per user) is in [docs/integration.md](docs/integration.md).

## Production / shared account

### 1. Create a private deployment file

**Run the wizard.** `setup.py` asks for every key of
`config/production.json`, validates each answer exactly as `cdk synth`
would, checks it against the account when credentials are available
(issuer discovery and JWKS, model access in the Region, the existing
invocation logging configuration, Lambda concurrency, invoker principals),
refuses to keep the template's example values, and writes
`config/production.local.json` (plus `config/workloads.json` when you add
workloads). It ends with the monthly cost estimate and the tasks other
teams must do: the console redirect URI to register, the token claims, the
bypass-prevention SCP of step 5 filled in with the workload roles, models
to enable, and the roles to grant `lambda:InvokeFunctionUrl`.

```bash
cd sample-bedrock-spend-controls
python3 -m venv .venv && .venv/bin/pip install -r requirements-dev.txt
.venv/bin/python setup.py --profile-template production \
  --profile your-production-profile --region us-east-1 \
  --save-answers ~/bedrock-spend-controls-answers.json
```

Enter keeps the value in brackets, `-` clears a value, Ctrl-C aborts
without writing. `--save-answers` records the answers; `--answers FILE
--yes` replays them without questions in another account or in CI, and
running the wizard again on an existing output file edits it. `--deploy`
runs the full preflight on the written file and then `install.sh --config`
after showing the command. Reference:
[docs/installer.md](docs/installer.md#setuppy-configuration-wizard).

**Or copy the template** and edit it by hand. Keep the private copy next to
it so the relative `model_config` path stays valid; `config/*.local.json`
is ignored by Git.

```bash
cd sample-bedrock-spend-controls/cdk
cp config/production.json config/production.local.json
```

The template:

```json
{
  "alert_email": "platform-alerts@example.com",
  "jwt_issuer": "https://idp.example.com",
  "jwt_audience": "bedrock-spend-controls",
  "jwt_user_claim": "custom:tenant_id",
  "admin_ui": false,
  "admin_jwt_claim": "",
  "admin_jwt_value": "",
  "auto_provision_users": false,
  "default_limits": {
    "daily": {
      "usd": 25.0,
      "input_tokens": 10000000,
      "output_tokens": 2000000
    },
    "weekly": null,
    "monthly": null
  },
  "warn_threshold": 0.75,
  "usage_retention_days": 90,
  "retain_tables_on_delete": true,
  "vended_ttl_seconds": 900,
  "permission_lease_seconds": 300,
  "refresh_overlap_seconds": 10,
  "refresh_jitter_seconds": 5,
  "vend_rate_limit_per_minute": 6,
  "revocation_policy_shards": 19,
  "revocation_reconcile_minutes": 5,
  "manage_invocation_logging": false,
  "invocation_log_group_name": "/aws/bedrock/modelinvocations",
  "invoker_principal_arns": [
    "arn:aws:iam::111122223333:role/BedrockSpendControlsInvoker"
  ],
  "allowed_model_arns": [
    "arn:aws:bedrock:*:111122223333:inference-profile/us.anthropic.claude-sonnet-5",
    "arn:aws:bedrock:*::foundation-model/anthropic.claude-sonnet-5",
    "arn:aws:bedrock:*:111122223333:inference-profile/us.anthropic.claude-opus-4-7",
    "arn:aws:bedrock:*::foundation-model/anthropic.claude-opus-4-7",
    "arn:aws:bedrock:*::foundation-model/openai.gpt-oss-120b-1:0"
  ],
  "model_config": "model-pricing.json"
}
```

A cross-Region inference profile needs **two** entries: the profile ARN in
your account (`arn:aws:bedrock:*:<account>:inference-profile/<profile id>`)
and the underlying foundation model with a wildcard Region
(`arn:aws:bedrock:*::foundation-model/<model id>`), because Bedrock authorizes
the routed model call in whichever Region the profile selects. A model you
call directly needs only its `foundation-model` ARN. Even with these
entries, vended sessions are explicitly denied application inference
profiles, provisioned models, `StartAsyncInvoke`, and
`InvokeModelWithBidirectionalStream` (role policy and permissions boundary),
so the allowlist can never open the workload or unmetered paths.

Edit in `config/production.local.json`:

| Key | Set to |
|---|---|
| `alert_email` | Your operations distribution list |
| `jwt_issuer`, `jwt_audience`, `jwt_user_claim` | Your IdP's issuer URL, the audience of the tokens your backend holds, and the claim that identifies the quota subject |
| `invocation_log_group_name` | The log group that already receives Bedrock invocation logs in this Region |
| `invoker_principal_arns` | The exact backend and admin role ARNs that may call the Function URL |
| `allowed_model_arns` | The exact foundation-model and inference-profile ARNs your users may invoke, in your account (inference-profile ARN plus the `arn:aws:bedrock:*::foundation-model/<id>` it routes to) |
| `default_limits`, `warn_threshold`, `usage_retention_days` | Your quota policy ([quotas.md](docs/quotas.md)) |
| `admin_ui`, `admin_ui_client_id`, `admin_jwt_claim`, `admin_jwt_value` | Only if you host the console against your IdP (step 4) |
| `log_retention_days` | Lambda log retention (default 90; any CloudWatch Logs retention value) |
| `reserve_enforcement_concurrency` | Leave `true` unless the account's Lambda concurrency quota is 10 (see step 3) |
| `reconciliation_enabled`, `reconciliation_service_names`, `workloads` | Optional; see [configuration.md](docs/configuration.md#reconciliation) and [Per-workload quotas](#per-workload-quotas) |

Every key, its default, and its validation rule:
[docs/configuration.md](docs/configuration.md). Review `fallback_price` in
`config/model-pricing.json` against the most expensive model you allow
([pricing.md](docs/pricing.md)).

### 2. Validate logging before deployment

```bash
aws bedrock get-model-invocation-logging-configuration

aws logs describe-subscription-filters \
  --log-group-name /aws/bedrock/modelinvocations
```

Confirm that the log group receives Runtime invocation logs, that it has
subscription-filter capacity left (five per log group, not adjustable; this
stack adds one, or two with workloads), and that the central logging owner
agrees to this stack adding its filters.

### 3. Build, bootstrap, synthesize, and deploy

```bash
cd sample-bedrock-spend-controls/admin-ui
npm ci && npm run build          # only when admin_ui is true

cd ../cdk
export AWS_PROFILE=your-production-profile
export AWS_REGION=us-east-1
export AWS_DEFAULT_REGION=$AWS_REGION
export DEPLOYMENT_CONFIG=config/production.local.json

aws sso login --profile "$AWS_PROFILE"
aws sts get-caller-identity

python3 -m venv .venv
.venv/bin/python -m pip install --upgrade pip
.venv/bin/pip install -r requirements.txt
npm ci

npx cdk bootstrap
npx cdk synth  -c deployment_config="$DEPLOYMENT_CONFIG"
npx cdk deploy -c deployment_config="$DEPLOYMENT_CONFIG"
```

Confirm the SNS subscription and record the CloudFormation outputs in your
deployment system. The revocation layer attaches 20 managed policies to the
vended role (19 shards plus the emergency policy). That equals the IAM
default quota of 20 managed policies per role (adjustable up to 25), so the
role has no free attachment slot: check the applied value of *Managed
policies per role* in Service Quotas beforehand, and do not attach other
managed policies to `BedrockUserRole`.

The five enforcement workers (revocation, emergency, workload enforcer,
auto-block sweeper, enforcement dispatcher) each reserve one concurrent
execution so they can never race themselves on IAM writes. Accounts whose
Lambda *Concurrent executions* quota is 10 (some new or sandbox accounts;
the default is 1,000) cannot spare five reserved slots and the deploy fails
with an unreserved-concurrency error: set
`"reserve_enforcement_concurrency": false` in the deployment file, or
request a quota increase first.

### 4. Corporate IdP and console

The broker and the console federate with any OIDC-compliant issuer. The
console resolves endpoints from `/.well-known/openid-configuration`, signs
in with authorization-code + PKCE against a public (no-secret) client, and
exchanges the ID token at a Cognito Identity Pool for the SigV4 credentials
it signs Function URL requests with.

Set `admin_ui: true` together with your issuer, and the stack hosts the
console and creates the IAM OIDC provider and Identity Pool that trust it.
The Identity Pool uses a rules-based role mapping: only a signed-in user
whose `admin_jwt_claim` contains `admin_jwt_value` receives the
`AdminConsoleRole` (and with it `lambda:InvokeFunctionUrl` on the broker);
everyone else who can sign in to the client is denied a role
(`AmbiguousRoleResolution: Deny`), so a non-admin login cannot reach the
Function URL at all.

```json
{
  "jwt_issuer": "https://idp.example.com",
  "jwt_audience": "bedrock-spend-controls",
  "admin_ui": true,
  "admin_ui_client_id": "spa-public-client-id",
  "admin_jwt_claim": "groups",
  "admin_jwt_value": "bedrock-quota-admins"
}
```

- `admin_ui_client_id` is the SPA's public OAuth client in your IdP. Prefer
  a client separate from `jwt_audience`: the broker then honours the console
  audience only on `/admin/*` and `jwt_audience` (the first configured
  audience) only on `POST /v1/credentials`, so a console login can never
  vend Bedrock credentials and an end-user token, which your application
  backends hold, can never reach the admin API. Omitting it makes the
  console share the `jwt_audience` client, and the two scopes become one
  audience.
- After the first deploy, register the `AdminUiCallbackUrl` output as the
  redirect URI on that client. The CloudFront URL exists only after
  deployment, so this is a second step.
- The client must allow browser (CORS) calls to the token endpoint. In
  Microsoft Entra ID register the redirect URI under the *Single-page
  application* platform; in Okta or Auth0 use a public SPA client. If the
  IdP needs a scope for refresh tokens (Entra: `offline_access`) and it is
  not granted, the console re-authenticates silently on expiry.
- If the token endpoint is on a different origin than the issuer, list that
  origin in `admin_ui_connect_origins` so the console's
  Content-Security-Policy allows it.
- Sign-out uses the discovered `end_session_endpoint`.

To host the console elsewhere, build `admin-ui/`, serve it with a
`config.js` like the one the stack writes, and allow that exact HTTPS origin
in the Function URL CORS policy (the stack configures CORS only for its own
CloudFront distribution; never use a wildcard origin):

```javascript
window.QUOTA_ADMIN_CONFIG = {
  gatewayUrl: "BROKER_API_URL",
  region: "us-east-1",
  issuer: "https://idp.example.com",
  clientId: "spa-public-client-id",
  identityPoolId: "IDENTITY_POOL_ID",
  scopes: "openid email profile"
};
```

`config.js` holds public identifiers only. The shared admin key is for
trusted CLI or backend use and must never reach a browser; browser
administrators are authorized by their JWT claim.

### 5. Prevent bypass

The quotas have no effect if application users retain another principal
that can call Bedrock directly. Choose one:

- Attach the stack's `DenyDirectBedrockPolicyArn` (managed policy
  `deny-direct-bedrock-invocation-<region>`; IAM is account-global, so the
  name carries the Region to allow one stack per Region) to every non-vended
  role.
- Apply a permissions boundary.
- Apply an organizational SCP.

Example SCP with the deployed `BedrockUserRoleArn` as the only inference
exception. `StartAsyncInvoke` and `InvokeModelWithBidirectionalStream` are
listed because they are not captured by model-invocation logging:

```json
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Sid": "RequireQuotaBrokerForBedrockRuntime",
      "Effect": "Deny",
      "Action": [
        "bedrock:InvokeModel",
        "bedrock:InvokeModelWithResponseStream",
        "bedrock:StartAsyncInvoke",
        "bedrock:InvokeModelWithBidirectionalStream",
        "bedrock:CallWithBearerToken",
        "bedrock-mantle:CreateInference",
        "bedrock-mantle:CallWithBearerToken"
      ],
      "Resource": "*",
      "Condition": {
        "ArnNotEquals": {
          "aws:PrincipalArn": "BEDROCK_USER_ROLE_ARN"
        }
      }
    }
  ]
}
```

The two `bedrock-mantle:*` actions are included because the Bedrock Mantle
endpoint is not captured by model-invocation logging: any principal that can
call it spends outside the ledger. The vended role never receives the Mantle
actions and is explicitly denied the two unmetered `bedrock:` actions, so the
exception does not reopen the gap. If you use workloads, add their role ARNs
to the exception as well. Validate any SCP in a non-production OU first.

### 6. Production acceptance tests

Verify each of the following before go-live:

1. An unsigned broker request returns `401` or `403`.
2. An allowed invoker role with a valid JWT receives STS credentials.
3. An invalid issuer, audience, signature, expiry, or missing claim is
   rejected with `401`.
4. Vended credentials can invoke only the resources in `allowed_model_arns`.
5. A normal application role cannot invoke Bedrock directly.
6. An invocation appears in the ledger through the log subscription.
7. Re-delivering the same `requestId` does not increment usage twice.
8. Warning and block SNS notifications arrive.
9. A blocked identity cannot renew its lease (`403 quota_blocked`).
10. Bedrock authorization fails after the permission-lease deadline even
    though `sts_expiration` is later.
11. `DetectionLagMilliseconds` is reported on the Operations tab.
12. A blocked identity's in-flight session is denied after IAM propagation;
    `RevocationSyncSuccess` is emitted and `revoked_identities_desired`
    reflects it.
13. Emergency activation closes vending (`503 emergency_stop`) before the
    role-wide deny applies; recovery removes the deny before vending reopens.
14. An unknown model is priced at the fallback and raises `pricing_fallback`.
15. Deleting a test stack with `retain_tables_on_delete: true` retains the
    tables.
16. Duplicate create returns `409 user_already_exists`; a stale `If-Match`
    returns `409 version_conflict`; a reused `Idempotency-Key` with a
    different body returns `409 idempotency_conflict`; an exact replay
    returns the original result.
17. Successful routine writes return the complete user and a new `ETag`, and
    appear in the per-user and global audit with the supplied reason.

## Per-workload quotas

A workload is an application that calls `bedrock-runtime` with its own IAM
role: no JWT, no vend, no client library. It is attributed by the
application inference profile it invokes and enforced by an inline deny on
its role. The developer's view is in
[docs/integration.md](docs/integration.md#per-workload-integration); these
are the operator steps.

1. **Describe the roster.** Copy `cdk/config/workloads.example.json` to
   `cdk/config/workloads.json` (ignored by Git):

   ```json
   {
     "workloads": [
       {
         "name": "payments-batch",
         "model": "us.anthropic.claude-opus-4-7",
         "role_arn": "arn:aws:iam::111122223333:role/payments-batch-app"
       },
       { "name": "reports-generator", "model": "anthropic.claude-haiku-4-5-20251001-v1:0" }
     ]
   }
   ```

   `name` must match `[a-z0-9][a-z0-9-]{0,47}`; `model` is a foundation-model
   ID or cross-Region inference-profile ID (never an ARN); `role_arn` is a
   single same-account IAM role ARN (no wildcards; synthesis rejects a role
   in another account) and is strongly recommended. Each workload needs its
   own role: synthesis rejects a `role_arn` that appears twice, because the
   deny is a role-wide inline policy and one workload's unblock would
   otherwise lift another's deny.

2. **Deploy** with `-c workloads=config/workloads.json` (or the `workloads`
   key in the deployment file). Per workload the stack creates an
   application inference profile `spend-controls-<name>` tagged
   `bedrock-spend-controls-workload=<name>`, and, with `role_arn`, attaches
   an invoke policy to the role that allows the profile plus the routed
   models conditioned on `bedrock:InferenceProfileArn`, so the role cannot
   invoke anything except through its profile. The enforcer's IAM
   permissions are scoped to exactly the enrolled role ARNs. The roster is
   written to the `WorkloadRosterParameter` SSM parameter, which the broker
   reads with a five-minute cache.

3. **Hand over the output.** Give the application team the
   `WorkloadProfileArn<Name>` output; they use it as `modelId`.

4. **Without `role_arn`** the invoke policy is emitted as the
   `WorkloadPolicySnippet<Name>` output for the role's owner to attach. The
   workload is metered and alerted but cannot be blocked: it reports
   `enforcement_ready: false` and shows as *Metering only* in the console,
   and a block on it raises `WorkloadEnforcementSkipped` plus an SNS message.
   Add `role_arn` and redeploy to promote it.

5. **Operate** with the standard routes and `user_id=workload:<name>`. The
   row appears after the workload's first metered invocation
   (auto-provisioned with `default_limits`, priced by the profile's
   underlying model); until then the console shows *Awaiting traffic*.
   `GET /admin/workloads` returns the roster joined with the metered rows.
   The workload enforcer attaches the inline deny
   `bedrock-spend-controls-workload-deny-<region>-<stack>` within metering
   lag plus IAM propagation of a block, and removes it once every enabled
   period is under quota again
   ([runbook](docs/runbooks/components/workload-enforcer.md)).

6. **Remove a workload** in two steps. First unblock it (or restore its
   budget) and wait one enforcement cycle (5 minutes) so the enforcer
   detaches the deny from its role; then delete the entry from
   `workloads.json` and redeploy. Removing a blocked workload from the roster
   first leaves its deny attached, because the enforcer no longer knows the
   role; you would have to delete the inline policy by hand
   (`aws iam delete-role-policy`). The redeploy deletes the application
   inference profile; the `workload:<name>` row stays in the users table
   (shown as *Unregistered*) until its usage retention expires.

Scale envelope: 1,000 application inference profiles and 1,000 IAM roles per
account (adjustable quotas). Reconciliation per workload needs the
cost-allocation tag activated in the payer account
([configuration.md](docs/configuration.md#reconciliation)).

## Upgrading an existing deployment

Redeploying this version over a stack created from an earlier revision
replaces some resources; plan for the following.

| Resource | What happens | Action |
|---|---|---|
| `deny-direct-bedrock-invocation-<region>` managed policy | Replaced (new name, new ARN) | Re-attach the new `DenyDirectBedrockPolicyArn` wherever the old policy was attached |
| CloudWatch dashboard | Replaced as `bedrock-spend-controls-<region>`: dashboard names are account-wide, so the suffix lets one account run a stack per Region | Update bookmarks; the dashboard holds no data of its own |
| CloudFront response headers policy and origin access control | Renamed `bedrock-spend-controls-admin-ui-<region>` (CloudFront names are account-wide); the origin access control is recreated | None; the distribution and its URL stay |
| All CloudWatch alarms | Replaced with fixed names `<stack>-<key>`; alarm history resets | Update any external alarm subscriptions or dashboards that reference alarm names |
| SSM price parameter | CloudFormation deletes the old one; the resolver writes the new compressed parameter (`ModelPricesParameterName`) | None; metering falls back to the conservative price (alarmed) only if the parameter is unreadable at a cold start |
| Identity Pool authenticated role | Replaced by `AdminConsoleRole` with a rules mapping on `admin_jwt_claim` | Console users sign in again; non-admin logins no longer receive credentials |
| `QuotaPeriods` Lambda layer | New layer version | None |
| Lambda log groups | Explicit log groups with `log_retention_days` (default 90) are created; the groups Lambda auto-created earlier remain | Delete the old `/aws/lambda/<function>` groups once you no longer need their history |
| Usage-processor DLQ and 10 new alarms | Added | Subscribe the new alarms' runbooks ([docs/runbooks/README.md](docs/runbooks/README.md)) |
| `ModelPriceSnapshot` output | Now ends with `unresolved=<n>`: a catalog model the Region does not price is skipped at deploy instead of failing it ([pricing.md](docs/pricing.md#models-the-region-does-not-price)) | Expect `unresolved=0` where every catalog model is sold; otherwise pin the listed models in `price_overrides` or keep them out of `allowed_model_arns` |

Not replaced: the DynamoDB tables, `BedrockUserRole`, and the invocation
log group. One stack per Region per account is supported for the demo
profile; a production profile with `admin_ui: true` and a bring-your-own
issuer creates an IAM OIDC provider for that issuer, which is account-wide,
so a second Region needs a different issuer or `admin_ui: false`. The `EnableBedrockInvocationLogging` custom
resource now also runs on update, so a redeploy repairs the account-wide
logging setting if something changed it. The workload enforcer renames the
inline deny on workload roles automatically on its next run (the legacy
`bedrock-spend-controls-workload-deny` policy is removed).

## Clean up

```bash
cd sample-bedrock-spend-controls
./install.sh --destroy --region us-east-1     # asks, runs cdk destroy, lists what is retained
# or, by hand:
(cd cdk && npx cdk destroy -c deployment_config=config/demo.json)
```

`install.sh --destroy` is the supported teardown
([docs/installer.md](docs/installer.md#--destroy)); pass `--config
<file>` for a deployment that did not use the demo file.
With `retain_tables_on_delete: true` (as in `config/production.json`) the
tables use `RETAIN`, carry deletion protection, and survive stack deletion.
Stack-managed invocation logging resources are always retained because the
stack cannot restore a prior account-wide logging configuration. To deploy
again in the same Region after a destroy, delete or rename the retained log
group `/bedrock/spend-controls/model-invocations` first, or pass it to the
new stack with `manage_invocation_logging: false` and
`invocation_log_group_name`. Review and remove retained resources only
through an explicit data-retention and logging-owner decision.
