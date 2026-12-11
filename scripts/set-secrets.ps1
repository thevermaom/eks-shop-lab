<#
  Puts the secret VALUES into AWS Secrets Manager. Run once after `terraform apply`, and again to change a value.

    .\scripts\set-secrets.ps1              # asks for Razorpay key id + secret and the Cloudflare token
    .\scripts\set-secrets.ps1 -Only razorpay
    .\scripts\set-secrets.ps1 -MockRazorpay   # no Razorpay account: store a generated signing secret
                                              # for the simulated gateway (helm value paymentMode: mock)

  Why a script: the values are typed at a hidden prompt, so they never appear in PowerShell history,
  in this repo, or in Terraform state. They go to AWS through a temp file (not the command line,
  which other processes can read) that is deleted right after.

  Where to get them:
    Razorpay   dashboard.razorpay.com -> switch to Test Mode -> Account & Settings -> API Keys -> Generate Test Key
    Cloudflare dash.cloudflare.com -> My Profile -> API Tokens -> Create Token -> "Edit zone DNS", zone omverma.trade
#>

# Options you can pass on the command line.
param(
    # -Only razorpay / -Only cloudflare sets just one secret; the default 'all' sets both.
    [ValidateSet('all', 'razorpay', 'cloudflare')]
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
    # Razorpay is done, so "all" now only means Cloudflare.
    if ($Only -eq 'all') { $Only = 'cloudflare' }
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

# Remind how to make Kubernetes pick up the new value right away instead of within the hour.
Write-Host "`nExternal Secrets picks up changes within its refresh interval. To sync now:"
Write-Host '  kubectl annotate externalsecret -n shop razorpay force-sync=$(Get-Date -UFormat %s) --overwrite'
