<#
  Puts the secret VALUES into AWS Secrets Manager. Run once after `terraform apply`, and again to change a value.

    .\scripts\set-secrets.ps1              # asks for Razorpay key id + secret and the Cloudflare token
    .\scripts\set-secrets.ps1 -Only razorpay
    .\scripts\set-secrets.ps1 -MockRazorpay   # no Razorpay account: store a generated signing secret
                                              # for the simulated gateway (helm value paymentMode: mock)
    .\scripts\set-secrets.ps1 -Only grafana   # Grafana Cloud push URLs, user ids and token (monitoring)
    .\scripts\set-secrets.ps1 -Only slack     # Slack webhook for the payment messages in #shop-cart

  Why a script: the values are typed at a hidden prompt, so they never appear in PowerShell history,
  in this repo, or in Terraform state. They go to AWS through a temp file (not the command line,
  which other processes can read) that is deleted right after.

  Where to get them:
    Razorpay   dashboard.razorpay.com -> switch to Test Mode -> Account & Settings -> API Keys -> Generate Test Key
    Cloudflare dash.cloudflare.com -> My Profile -> API Tokens -> Create Token -> "Edit zone DNS", zone omverma.trade
    Grafana    grafana.com -> My Account -> your stack (orangeelephant1089):
                 Prometheus -> Details: "Remote Write Endpoint" (prom_url) and "Username / Instance ID" (prom_user)
                 Loki       -> Details: URL (loki_url, /loki/api/v1/push is added) and "User" (loki_user)
               Access Policies -> Create: scopes metrics:write + logs:write -> Add token (token, starts glc_)
#>

# Options you can pass on the command line.
param(
    # -Only razorpay / cloudflare / grafana sets just one secret; the default 'all' sets every one.
    [ValidateSet('all', 'razorpay', 'cloudflare', 'grafana', 'slack')]
    [string]$Only = 'all',
    # -MockRazorpay: generate a signing secret instead of asking for Razorpay keys.
    [switch]$MockRazorpay,
    # AWS region of the secrets.
    [string]$Region = 'ap-south-1'
)
# Stop the script at the first error instead of carrying on.
$ErrorActionPreference = 'Stop'

# Ask for a value without showing it on screen, and return it as plain text.
function Read-Secret([string]$Prompt) {
    # -AsSecureString hides what you type.
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    # Convert the protected string to normal text in memory...
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    # ...and wipe the temporary copy from memory afterwards.
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

# Store a set of key/value pairs as JSON in one Secrets Manager secret.
function Set-SecretValue([string]$Name, [hashtable]$Value) {
    # Make a temporary file.
    $tmp = [IO.Path]::GetTempFileName()
    try {
        # Write the values as compact JSON. UTF-8 without BOM: the AWS CLI would otherwise store the BOM as part of the JSON.
        [IO.File]::WriteAllText($tmp, ($Value | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
        # Upload the file's contents as the secret's new value (file:// = read from the file).
        aws secretsmanager put-secret-value --region $Region --secret-id $Name --secret-string "file://$tmp" --query VersionId --output text
        # The aws command reports failure through its exit code.
        if ($LASTEXITCODE -ne 0) { throw "put-secret-value failed for $Name" }
        Write-Host "Stored $Name" -ForegroundColor Green
    }
    # Always delete the temporary file, even after an error.
    finally { Remove-Item $tmp -Force }
}

# Simulated payment gateway: no Razorpay keys needed.
if ($MockRazorpay) {
    # Random 32-byte signing secret for the simulated gateway. Nobody needs to see it: the order pod
    # both signs (mock-pay) and verifies with it. Only Cloudflare still needs a real value.
    $bytes = New-Object byte[] 32
    # Fill the 32 bytes with cryptographically secure random values.
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    # Turn the bytes into a 64-character hex string.
    $secret = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    # Store it with a placeholder key id.
    Set-SecretValue 'shop/razorpay' @{ key_id = 'mock_simulated_gateway'; key_secret = $secret }
    # Razorpay is done: the block below skips itself with -MockRazorpay, so "all" goes on with Cloudflare and Grafana.
}

# Real Razorpay test keys.
if ($Only -in 'all', 'razorpay' -and -not $MockRazorpay) {
    # The key id isn't secret, so it's typed visibly.
    $keyId = Read-Host -Prompt 'Razorpay TEST key id (starts with rzp_test_)'
    # Refuse live keys: this lab must never move real money.
    if ($keyId -notlike 'rzp_test_*') { throw 'That is not a test key id. This lab only uses Razorpay Test Mode.' }
    # The secret is typed hidden.
    $keySecret = Read-Secret 'Razorpay TEST key secret (hidden)'
    Set-SecretValue 'shop/razorpay' @{ key_id = $keyId; key_secret = $keySecret }
}

# Cloudflare API token (used by ExternalDNS to write the DNS record).
if ($Only -in 'all', 'cloudflare') {
    $token = Read-Secret 'Cloudflare API token, Edit zone DNS on omverma.trade (hidden)'
    Set-SecretValue 'shop/cloudflare' @{ api_token = $token }
}

# Grafana Cloud: where Alloy pushes metrics and logs (monitoring/alloy-values.yaml). URLs and user ids are not
# secret, so they're typed visibly; only the token is hidden.
if ($Only -in 'all', 'grafana') {
    $promUrl = (Read-Host -Prompt 'Grafana Cloud Prometheus remote write URL (https://prometheus-prod-...grafana.net/api/prom/push)').Trim().TrimEnd('/')
    if ($promUrl -notlike 'https://*') { throw 'The Prometheus URL must start with https://' }
    # Accept the data source URL too: add the push path if it's missing.
    if ($promUrl -notlike '*/api/prom/push') { $promUrl = ($promUrl -replace '/api/prom$', '') + '/api/prom/push' }
    $promUser = (Read-Host -Prompt 'Grafana Cloud Prometheus username / instance id (a number)').Trim()
    $lokiUrl = (Read-Host -Prompt 'Grafana Cloud Loki URL (https://logs-prod-...grafana.net)').Trim().TrimEnd('/')
    if ($lokiUrl -notlike 'https://*') { throw 'The Loki URL must start with https://' }
    if ($lokiUrl -notlike '*/loki/api/v1/push') { $lokiUrl += '/loki/api/v1/push' }
    $lokiUser = (Read-Host -Prompt 'Grafana Cloud Loki user (a number)').Trim()
    if ($promUser -notmatch '^\d+$' -or $lokiUser -notmatch '^\d+$') { throw 'The Prometheus and Loki users are numbers.' }
    $gcToken = Read-Secret 'Grafana Cloud access policy token with metrics:write + logs:write (hidden)'
    Set-SecretValue 'shop/grafana-cloud' @{ prom_url = $promUrl; prom_user = $promUser; loki_url = $lokiUrl; loki_user = $lokiUser; token = $gcToken }
}

# Slack webhook of channel #shop-cart: the order service posts "Payment received / failed" there.
# It's a secret (anyone with it can post to the channel), so it's typed hidden.
if ($Only -in 'all', 'slack') {
    $hook = (Read-Secret 'Slack webhook URL for #shop-cart, https://hooks.slack.com/services/... (hidden)').Trim()
    if ($hook -notlike 'https://hooks.slack.com/*') { throw 'A Slack webhook URL starts with https://hooks.slack.com/' }
    Set-SecretValue 'shop/slack' @{ webhook_url = $hook }
}

# Remind how to make Kubernetes pick up the new value right away instead of within the hour.
Write-Host "`nExternal Secrets picks up changes within its refresh interval. To sync now:"
Write-Host '  kubectl annotate externalsecret -n shop razorpay force-sync=$(Get-Date -UFormat %s) --overwrite'
Write-Host '  kubectl annotate externalsecret -n monitoring grafana-cloud force-sync=$(Get-Date -UFormat %s) --overwrite'
