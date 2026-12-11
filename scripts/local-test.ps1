<#
  Local smoke test against `docker compose up` (no AWS, costs nothing):
    cache write -> HIT -> DEL key -> MISS from Postgres -> checkout -> PENDING order -> signed verify -> PAID.

    docker compose up -d --build
    .\scripts\local-test.ps1

  Uses offline Razorpay mode: the verify step signs with the local test secret from docker-compose.yml,
  exactly the way Razorpay signs real payments (HMAC-SHA256 of "order_id|payment_id").
#>

# The signing secret; must match RAZORPAY_KEY_SECRET in docker-compose.yml.
param([string]$Secret = 'local-test-secret')
# Stop at the first error.
$ErrorActionPreference = 'Stop'
# Local addresses of the two services.
$cart = 'http://localhost:8001/api/cart'
$order = 'http://localhost:8002/order'
# A random user name, so each run starts with an empty cart.
$user = "local$(Get-Random -Maximum 99999)"

# Print a step heading.
function Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
# Stop with FAILED if the condition is false, otherwise print "ok".
function Check($cond, $text) { if (-not $cond) { throw "FAILED: $text" }; Write-Host "ok  $text" -ForegroundColor Green }

# Add 2 books.
Step "add item for $user (writes Postgres, then Redis)"
$r = Invoke-RestMethod -Method Post "$cart/$user/items" -ContentType 'application/json' -Body '{"sku":"book","qty":2}'
Check ($r.items.Count -eq 1 -and $r.total_paise -eq 99800) 'cart has 2 books, total 99800 paise'

# Read: must be a cache hit.
Step 'read twice: second read must come from Redis'
$r = Invoke-RestMethod "$cart/$user"
Check ($r.source -eq 'redis') "source = $($r.source)"

# Delete the Redis key, then read: must be a miss (from Postgres), then a hit again.
Step 'delete the Redis key, read again: must come from Postgres and refill'
docker compose exec -T redis redis-cli DEL "cart:$user" | Out-Null
$r = Invoke-RestMethod "$cart/$user"
Check ($r.source -eq 'rds') "after DEL source = $($r.source)"
$r = Invoke-RestMethod "$cart/$user"
Check ($r.source -eq 'redis') "refilled, next read source = $($r.source)"

# Checkout: creates a PENDING order and empties the cart.
Step 'checkout: cart calls order by service name'
$o = Invoke-RestMethod -Method Post "$cart/$user/checkout"
Check ($o.status -eq 'PENDING' -and $o.order_id) "order $($o.order_id) PENDING, razorpay_order_id=$($o.razorpay_order_id)"
$r = Invoke-RestMethod "$cart/$user"
Check ($r.items.Count -eq 0) 'cart emptied after checkout'

# A payment with a made-up signature must be refused with HTTP 400.
Step 'verify with a WRONG signature: must be refused'
$bad = @{ razorpay_order_id = $o.razorpay_order_id; razorpay_payment_id = 'pay_local1'; razorpay_signature = 'deadbeef' } | ConvertTo-Json
try { Invoke-RestMethod -Method Post "$order/$($o.order_id)/verify" -ContentType 'application/json' -Body $bad | Out-Null; $refused = $false }
catch { $refused = $_.Exception.Response.StatusCode.value__ -eq 400 }
Check $refused 'bad signature -> 400'

# Compute the correct signature the way Razorpay does, and verify: must become PAID.
Step 'verify with a correct HMAC-SHA256 signature: must become PAID'
# HMAC-SHA256 keyed with the secret...
$hmac = New-Object System.Security.Cryptography.HMACSHA256 (,[Text.Encoding]::UTF8.GetBytes($Secret))
# ...of "order_id|payment_id", written as hex.
$sig = -join ($hmac.ComputeHash([Text.Encoding]::UTF8.GetBytes("$($o.razorpay_order_id)|pay_local1")) | ForEach-Object { $_.ToString('x2') })
$good = @{ razorpay_order_id = $o.razorpay_order_id; razorpay_payment_id = 'pay_local1'; razorpay_signature = $sig } | ConvertTo-Json
$p = Invoke-RestMethod -Method Post "$order/$($o.order_id)/verify" -ContentType 'application/json' -Body $good
Check ($p.status -eq 'PAID' -and $p.razorpay_payment_id -eq 'pay_local1') "order $($o.order_id) PAID"

# Show the matching log lines from both services.
Step 'logs'
docker compose logs --no-log-prefix cart order | Select-String "CACHE|order_id=$($o.order_id)" | Select-Object -Last 10
Write-Host "`nAll local checks passed." -ForegroundColor Green
