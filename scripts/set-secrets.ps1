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
param(
    [ValidateSet('all', 'razorpay', 'cloudflare')]
    [string]$Only = 'all',
    [switch]$MockRazorpay,
    [string]$Region = 'ap-south-1'
)
$ErrorActionPreference = 'Stop'

function Read-Secret([string]$Prompt) {
    $secure = Read-Host -Prompt $Prompt -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

function Set-SecretValue([string]$Name, [hashtable]$Value) {
    $tmp = [IO.Path]::GetTempFileName()
    try {
        # UTF-8 without BOM: the AWS CLI would otherwise store the BOM as part of the JSON
        [IO.File]::WriteAllText($tmp, ($Value | ConvertTo-Json -Compress), (New-Object Text.UTF8Encoding $false))
        aws secretsmanager put-secret-value --region $Region --secret-id $Name --secret-string "file://$tmp" --query VersionId --output text
        if ($LASTEXITCODE -ne 0) { throw "put-secret-value failed for $Name" }
        Write-Host "Stored $Name" -ForegroundColor Green
    }
    finally { Remove-Item $tmp -Force }
}

if ($MockRazorpay) {
    # Random 32-byte signing secret for the simulated gateway. Nobody needs to see it: the order pod
    # both signs (mock-pay) and verifies with it. Only Cloudflare still needs a real value.
    $bytes = New-Object byte[] 32
    [Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
    $secret = -join ($bytes | ForEach-Object { $_.ToString('x2') })
    Set-SecretValue 'shop/razorpay' @{ key_id = 'mock_simulated_gateway'; key_secret = $secret }
    if ($Only -eq 'all') { $Only = 'cloudflare' }
}

if ($Only -in 'all', 'razorpay' -and -not $MockRazorpay) {
    $keyId = Read-Host -Prompt 'Razorpay TEST key id (starts with rzp_test_)'
    if ($keyId -notlike 'rzp_test_*') { throw 'That is not a test key id. This lab only uses Razorpay Test Mode.' }
    $keySecret = Read-Secret 'Razorpay TEST key secret (hidden)'
    Set-SecretValue 'shop/razorpay' @{ key_id = $keyId; key_secret = $keySecret }
}

if ($Only -in 'all', 'cloudflare') {
    $token = Read-Secret 'Cloudflare API token, Edit zone DNS on omverma.trade (hidden)'
    Set-SecretValue 'shop/cloudflare' @{ api_token = $token }
}

Write-Host "`nExternal Secrets picks up changes within its refresh interval. To sync now:"
Write-Host '  kubectl annotate externalsecret -n shop razorpay force-sync=$(Get-Date -UFormat %s) --overwrite'
