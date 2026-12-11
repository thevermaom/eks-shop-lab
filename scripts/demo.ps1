<#
  The four demo scenes, run against the live cluster. Each scene's commands and output are saved to
  docs/demo-logs/<n>-<scene>.log so someone else can see exactly what happened.

    .\scripts\demo.ps1                 # all scenes (scene 2 pauses while you pay in the browser)
    .\scripts\demo.ps1 -Scene 1        # just one
    .\scripts\demo.ps1 -AutoPay        # scene 2 pays through the simulated gateway's API instead of
                                       # the browser (tampered payment first, then a valid one)

  Scenes: 1 cache hit -> expire -> RDS   2 checkout + trace one order   3 order document   4 delete a pod
#>

# Options you can pass on the command line.
param(
    # Which scenes to run (default: all four).
    [int[]]$Scene = @(1, 2, 3, 4),
    # The shop's public address.
    [string]$Url = 'https://shop.omverma.trade',
    # The cart user to use.
    [string]$User = 'u1',
    # The Kubernetes namespace of the app.
    [string]$Ns = 'shop',
    # Pay through the API instead of the browser (no clicking needed).
    [switch]$AutoPay
)
# Stop at the first error.
$ErrorActionPreference = 'Stop'
# The repo folder and the folder the logs go to (created if missing).
$root = Split-Path $PSScriptRoot -Parent
$logDir = Join-Path $root 'docs/demo-logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
# The current scene's log file (set by Start-Scene).
$script:log = $null

# Begin a scene: start a fresh log file with a title and the time, and print a banner.
function Start-Scene([string]$file, [string]$title) {
    $script:log = Join-Path $logDir $file
    $head = "# $title`n# $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')`n"
    [IO.File]::WriteAllText($script:log, $head)
    Write-Host "`n==================== $title ====================" -ForegroundColor Cyan
}
# Print a line on screen AND append it to the log file.
function Write-Log([string]$text, [string]$color = 'Gray') {
    Write-Host $text -ForegroundColor $color
    Add-Content -Path $script:log -Value $text
}
# Show a command, run it, log its output (errors included, 2>&1), and return the output.
function Run([string]$shown, [scriptblock]$cmd) {
    Write-Log "`n> $shown" 'Yellow'
    $out = & $cmd 2>&1 | Out-String
    Write-Log $out.TrimEnd()
    return $out
}
# Call the shop's API and return the parsed JSON. $body (optional) is sent as JSON.
function Get-Json([string]$method, [string]$path, $body = $null) {
    $req = @{ Method = $method; Uri = "$Url$path"; ContentType = 'application/json' }
    if ($body) { $req.Body = ($body | ConvertTo-Json -Compress) }
    Invoke-RestMethod @req
}
# Run a line of Python inside a running pod of the given Deployment: the pod already has the DB
# credentials, Redis address and AWS access, so nothing secret is needed on this laptop.
function Invoke-InPod([string]$deploy, [string]$python) {
    kubectl exec -n $Ns "deploy/$deploy" -- python -c $python
}

# ---------------------------------------------------------------------------------------------
# Scene 1: cache hit, then expire the key, cart still loads from RDS.
if ($Scene -contains 1) {
    Start-Scene '1-cache.log' 'Scene 1: Redis cache hit, expire the key, cart still loads from RDS'
    # Add a book (writes RDS, then refreshes Redis).
    Run "POST $Url/api/cart/$User/items {sku: book, qty: 1}" { Get-Json Post "/api/cart/$User/items" @{ sku = 'book'; qty = 1 } | ConvertTo-Json -Depth 5 } | Out-Null
    # Read it: should come from Redis.
    Run "GET $Url/api/cart/$User   (expect source: redis)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    # Delete the cached copy from inside a cart pod: same effect as the 60 s TTL running out.
    Run "DEL cart:$User in Redis (same as the 60 s TTL running out)" {
        Invoke-InPod cart "import os,redis; r=redis.Redis.from_url(os.environ['REDIS_URL']); print('ttl before:', r.ttl('cart:$User'), 'deleted:', r.delete('cart:$User'))"
    } | Out-Null
    # Read again: cache miss, so it comes from RDS and Redis is refilled.
    Run "GET $Url/api/cart/$User   (expect source: rds, cache refilled)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    # And once more: back to Redis.
    Run "GET $Url/api/cart/$User   (expect source: redis again)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    # Show the CACHE HIT / CACHE MISS lines from both cart pods' logs.
    Run "kubectl logs -n $Ns -l app=cart --prefix | CACHE lines" {
        kubectl logs -n $Ns -l app=cart --prefix --tail=200 | Select-String "key=cart:$User" | Select-Object -Last 6
    } | Out-Null
}

# ---------------------------------------------------------------------------------------------
# Scene 2: checkout, pay, and follow one order ID through RDS, SQS and SNS.
if ($Scene -contains 2) {
    Start-Scene '2-checkout-trace.log' 'Scene 2: checkout, simulated payment (Razorpay-style signature check), trace one order through RDS, SQS and SNS'
    # Make sure the cart isn't empty.
    $cart = Get-Json Get "/api/cart/$User"
    if (-not $cart.items) { Get-Json Post "/api/cart/$User/items" @{ sku = 'mug'; qty = 1 } | Out-Null }
    # Check out: the cart service calls the order service by its in-cluster DNS name.
    $out = Run "POST $Url/api/cart/$User/checkout   (cart -> http://order-service.$Ns.svc.cluster.local/order)" {
        Get-Json Post "/api/cart/$User/checkout" | ConvertTo-Json -Depth 5
    }
    # Remember the new order and its ID.
    $order = $out | ConvertFrom-Json
    $id = $order.order_id
    if ($AutoPay) {
        # The same two calls the payment page makes. 1: a payment with a WRONG signature must be refused.
        Run "POST $Url/order/$id/mock-pay {outcome: tampered}, then POST /order/$id/verify   (expect 400)" {
            $t = Get-Json Post "/order/$id/mock-pay" @{ outcome = 'tampered' }
            try { Get-Json Post "/order/$id/verify" $t | ConvertTo-Json; 'unexpected: accepted' }
            catch { "HTTP $($_.Exception.Response.StatusCode.value__) $($_.ErrorDetails.Message)" }
        } | Out-Null
        # 2: a correctly signed payment: the server checks the signature, marks PAID and sends to SQS.
        Run "POST $Url/order/$id/mock-pay {outcome: success}, then POST /order/$id/verify   (expect PAID)" {
            $s = Get-Json Post "/order/$id/mock-pay" @{ outcome = 'success' }
            Get-Json Post "/order/$id/verify" $s | ConvertTo-Json -Depth 5
        } | Out-Null
        # Give the worker time to pick the message up from SQS and publish to SNS.
        Start-Sleep 15
    }
    else {
        # Open the payment page in your browser and wait for you to pay.
        Write-Log "`nOpen $($order.pay_url): try 'Try a tampered payment' (refused), then the Pay button." 'Green'
        Start-Process $order.pay_url
        Read-Host 'Press Enter after the page says PAID'
    }

    # RDS: read the order's row (status PAID, payment ID, SQS message ID) from inside an order pod.
    Run "RDS: SELECT the order row (from inside an order pod)" {
        Invoke-InPod order "import os,psycopg; c=psycopg.connect(host=os.environ['DB_HOST'],dbname=os.environ['DB_NAME'],user=os.environ['DB_USER'],password=os.environ['DB_PASSWORD'],sslmode='require'); print(c.execute('select id,status,amount_paise,razorpay_order_id,razorpay_payment_id,sqs_message_id from orders where id=%s',($id,)).fetchone())"
    } | Out-Null
    # The order service's log lines for this order (created, PAID, sent to SQS).
    Run "order pods: log lines for order_id=$id" {
        kubectl logs -n $Ns -l app=order --prefix --tail=500 | Select-String "order_id=$id " | Select-Object -Last 6
    } | Out-Null
    # The worker's log lines: received from SQS, published to SNS.
    Run "order-worker: received from SQS, published to SNS" {
        kubectl logs -n $Ns deploy/order-worker --tail=500 | Select-String "order_id=$id " | Select-Object -Last 4
    } | Out-Null
    # Both queues should show 0 messages: the worker consumed it and nothing failed.
    Run "SQS: queue and DLQ are empty again (message consumed)" {
        Push-Location (Join-Path $root 'terraform')
        try { $q = terraform output -raw sqs_queue_url; $d = terraform output -raw sqs_dlq_url } finally { Pop-Location }
        foreach ($u in $q, $d) {
            "$($u.Split('/')[-1]): " + (aws sqs get-queue-attributes --queue-url $u --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text)
        }
    } | Out-Null
    Write-Log "`nCheck your inbox for: 'Order $id confirmed'" 'Green'
    # Keep the order ID for scene 3.
    $script:orderId = $id
}

# ---------------------------------------------------------------------------------------------
# Scene 3: upload an order document to private S3 and get it back by order ID.
if ($Scene -contains 3) {
    Start-Scene '3-document.log' 'Scene 3: upload an order document to private S3 and retrieve it by order ID'
    # Use the order from scene 2, or ask for one.
    $id = if ($script:orderId) { $script:orderId } else { [int](Read-Host 'Order ID') }
    # Generate a receipt; the order service uploads it to S3 and saves its key in RDS.
    Run "POST $Url/order/$id/document   (generates a receipt, uploads to S3, saves the key in RDS)" {
        Get-Json Post "/order/$id/document" | ConvertTo-Json
    } | Out-Null
    # Ask for it by order ID: key looked up in RDS, a 5-minute presigned link returned.
    $doc = Get-Json Get "/order/$id/document"
    Run "GET $Url/order/$id/document   (key from RDS -> 5-minute presigned URL)" { $doc | Select-Object order_id, document_key, expires_in | ConvertTo-Json } | Out-Null
    # Download through that link.
    Run "download through the presigned URL" { (Invoke-WebRequest -UseBasicParsing $doc.url).Content } | Out-Null
    # Try the same file without the signature part of the link: the private bucket must refuse (403).
    Run "same object WITHOUT a signature (bucket is private, expect 403)" {
        $plain = ($doc.url -split '\?')[0]
        try { Invoke-WebRequest -UseBasicParsing $plain | Out-Null; 'unexpected: 200' }
        catch { "HTTP $($_.Exception.Response.StatusCode.value__) $($_.Exception.Response.StatusCode)" }
    } | Out-Null
}

# ---------------------------------------------------------------------------------------------
# Scene 4: delete a pod and show Kubernetes replacing it while the service keeps answering.
if ($Scene -contains 4) {
    Start-Scene '4-self-heal.log' 'Scene 4: delete a cart pod; the Deployment replaces it, the service stays up'
    # The two cart pods before.
    Run "kubectl get pods -n $Ns -l app=cart -o wide   (before)" { kubectl get pods -n $Ns -l app=cart -o wide } | Out-Null

    # Call the cart once a second for 40 s in the background while the pod is deleted.
    $job = Start-Job -ArgumentList "$Url/api/cart/$User" -ScriptBlock {
        param($u)
        1..40 | ForEach-Object {
            # Record the HTTP status, or ERR if the request failed.
            try { $c = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 $u).StatusCode } catch { $c = 'ERR' }
            "$(Get-Date -Format HH:mm:ss) $c"; Start-Sleep 1
        }
    }
    Start-Sleep 5
    # Pick the first cart pod and delete it (don't wait for it to be gone).
    $victim = kubectl get pods -n $Ns -l app=cart -o jsonpath='{.items[0].metadata.name}'
    Run "kubectl delete pod -n $Ns $victim" { kubectl delete pod -n $Ns $victim --wait=false } | Out-Null
    Start-Sleep 15
    # A new pod (new name) has taken its place.
    Run "kubectl get pods -n $Ns -l app=cart   (a new pod replaced it)" { kubectl get pods -n $Ns -l app=cart -o wide } | Out-Null
    # Kubernetes' own record of what happened.
    Run "kubectl get events -n $Ns   (what the ReplicaSet did)" {
        kubectl get events -n $Ns --sort-by=.lastTimestamp | Select-String 'cart-' | Select-Object -Last 6
    } | Out-Null
    # Collect the background job's results and count how many requests succeeded.
    $codes = Receive-Job $job -Wait -AutoRemoveJob
    Run "HTTP status of $Url/api/cart/$User, once a second during the delete" { $codes -join "`n" } | Out-Null
    $ok = @($codes | Where-Object { $_ -match ' 200$' }).Count
    Write-Log "`n$ok of $($codes.Count) requests returned 200." 'Green'
}

Write-Host "`nLogs saved in $logDir" -ForegroundColor Green
