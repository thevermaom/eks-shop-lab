<#
  The four demo scenes, run against the live cluster. Each scene's commands and output are saved to
  docs/demo-logs/<n>-<scene>.log so someone else can see exactly what happened.

    .\scripts\demo.ps1                 # all scenes (scene 2 pauses while you pay in the browser)
    .\scripts\demo.ps1 -Scene 1        # just one

  Scenes: 1 cache hit -> expire -> RDS   2 checkout + trace one order   3 order document   4 delete a pod
#>
param(
    [int[]]$Scene = @(1, 2, 3, 4),
    [string]$Url = 'https://shop.omverma.trade',
    [string]$User = 'u1',
    [string]$Ns = 'shop'
)
$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot -Parent
$logDir = Join-Path $root 'docs/demo-logs'
New-Item -ItemType Directory -Force $logDir | Out-Null
$script:log = $null

function Start-Scene([string]$file, [string]$title) {
    $script:log = Join-Path $logDir $file
    $head = "# $title`n# $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss zzz')`n"
    [IO.File]::WriteAllText($script:log, $head)
    Write-Host "`n==================== $title ====================" -ForegroundColor Cyan
}
function Write-Log([string]$text, [string]$color = 'Gray') {
    Write-Host $text -ForegroundColor $color
    Add-Content -Path $script:log -Value $text
}
# Show a command, run it, log its output
function Run([string]$shown, [scriptblock]$cmd) {
    Write-Log "`n> $shown" 'Yellow'
    $out = & $cmd 2>&1 | Out-String
    Write-Log $out.TrimEnd()
    return $out
}
function Get-Json([string]$method, [string]$path, $body = $null) {
    $req = @{ Method = $method; Uri = "$Url$path"; ContentType = 'application/json' }
    if ($body) { $req.Body = ($body | ConvertTo-Json -Compress) }
    Invoke-RestMethod @req
}
# Run Python inside an order pod: it already has DB credentials and AWS access
function Invoke-InPod([string]$deploy, [string]$python) {
    kubectl exec -n $Ns "deploy/$deploy" -- python -c $python
}

# ---------------------------------------------------------------------------------------------
if ($Scene -contains 1) {
    Start-Scene '1-cache.log' 'Scene 1: Redis cache hit, expire the key, cart still loads from RDS'
    Run "POST $Url/api/cart/$User/items {sku: book, qty: 1}" { Get-Json Post "/api/cart/$User/items" @{ sku = 'book'; qty = 1 } | ConvertTo-Json -Depth 5 } | Out-Null
    Run "GET $Url/api/cart/$User   (expect source: redis)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    Run "DEL cart:$User in Redis (same as the 60 s TTL running out)" {
        Invoke-InPod cart "import os,redis; r=redis.Redis.from_url(os.environ['REDIS_URL']); print('ttl before:', r.ttl('cart:$User'), 'deleted:', r.delete('cart:$User'))"
    } | Out-Null
    Run "GET $Url/api/cart/$User   (expect source: rds, cache refilled)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    Run "GET $Url/api/cart/$User   (expect source: redis again)" { Get-Json Get "/api/cart/$User" | ConvertTo-Json -Depth 5 } | Out-Null
    Run "kubectl logs -n $Ns -l app=cart --prefix | CACHE lines" {
        kubectl logs -n $Ns -l app=cart --prefix --tail=200 | Select-String "key=cart:$User" | Select-Object -Last 6
    } | Out-Null
}

# ---------------------------------------------------------------------------------------------
if ($Scene -contains 2) {
    Start-Scene '2-checkout-trace.log' 'Scene 2: checkout, simulated payment (Razorpay-style signature check), trace one order through RDS, SQS and SNS'
    $cart = Get-Json Get "/api/cart/$User"
    if (-not $cart.items) { Get-Json Post "/api/cart/$User/items" @{ sku = 'mug'; qty = 1 } | Out-Null }
    $out = Run "POST $Url/api/cart/$User/checkout   (cart -> http://order-service.$Ns.svc.cluster.local/order)" {
        Get-Json Post "/api/cart/$User/checkout" | ConvertTo-Json -Depth 5
    }
    $order = $out | ConvertFrom-Json
    $id = $order.order_id
    Write-Log "`nOpen $($order.pay_url): try 'Send a tampered payment' (refused), then 'Pay (simulated)'." 'Green'
    Start-Process $order.pay_url
    Read-Host 'Press Enter after the page says PAID'

    Run "RDS: SELECT the order row (from inside an order pod)" {
        Invoke-InPod order "import os,psycopg; c=psycopg.connect(host=os.environ['DB_HOST'],dbname=os.environ['DB_NAME'],user=os.environ['DB_USER'],password=os.environ['DB_PASSWORD'],sslmode='require'); print(c.execute('select id,status,amount_paise,razorpay_order_id,razorpay_payment_id,sqs_message_id from orders where id=%s',($id,)).fetchone())"
    } | Out-Null
    Run "order pods: log lines for order_id=$id" {
        kubectl logs -n $Ns -l app=order --prefix --tail=500 | Select-String "order_id=$id " | Select-Object -Last 6
    } | Out-Null
    Run "order-worker: received from SQS, published to SNS" {
        kubectl logs -n $Ns deploy/order-worker --tail=500 | Select-String "order_id=$id " | Select-Object -Last 4
    } | Out-Null
    Run "SQS: queue and DLQ are empty again (message consumed)" {
        Push-Location (Join-Path $root 'terraform')
        try { $q = terraform output -raw sqs_queue_url; $d = terraform output -raw sqs_dlq_url } finally { Pop-Location }
        foreach ($u in $q, $d) {
            "$($u.Split('/')[-1]): " + (aws sqs get-queue-attributes --queue-url $u --attribute-names ApproximateNumberOfMessages --query Attributes.ApproximateNumberOfMessages --output text)
        }
    } | Out-Null
    Write-Log "`nCheck your inbox for: 'Order $id confirmed'" 'Green'
    $script:orderId = $id
}

# ---------------------------------------------------------------------------------------------
if ($Scene -contains 3) {
    Start-Scene '3-document.log' 'Scene 3: upload an order document to private S3 and retrieve it by order ID'
    $id = if ($script:orderId) { $script:orderId } else { [int](Read-Host 'Order ID') }
    Run "POST $Url/order/$id/document   (generates a receipt, uploads to S3, saves the key in RDS)" {
        Get-Json Post "/order/$id/document" | ConvertTo-Json
    } | Out-Null
    $doc = Get-Json Get "/order/$id/document"
    Run "GET $Url/order/$id/document   (key from RDS -> 5-minute presigned URL)" { $doc | Select-Object order_id, document_key, expires_in | ConvertTo-Json } | Out-Null
    Run "download through the presigned URL" { (Invoke-WebRequest -UseBasicParsing $doc.url).Content } | Out-Null
    Run "same object WITHOUT a signature (bucket is private, expect 403)" {
        $plain = ($doc.url -split '\?')[0]
        try { Invoke-WebRequest -UseBasicParsing $plain | Out-Null; 'unexpected: 200' }
        catch { "HTTP $($_.Exception.Response.StatusCode.value__) $($_.Exception.Response.StatusCode)" }
    } | Out-Null
}

# ---------------------------------------------------------------------------------------------
if ($Scene -contains 4) {
    Start-Scene '4-self-heal.log' 'Scene 4: delete a cart pod; the Deployment replaces it, the service stays up'
    Run "kubectl get pods -n $Ns -l app=cart -o wide   (before)" { kubectl get pods -n $Ns -l app=cart -o wide } | Out-Null

    # Call the cart once a second for 40 s in the background while the pod is deleted
    $job = Start-Job -ArgumentList "$Url/api/cart/$User" -ScriptBlock {
        param($u)
        1..40 | ForEach-Object {
            try { $c = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 5 $u).StatusCode } catch { $c = 'ERR' }
            "$(Get-Date -Format HH:mm:ss) $c"; Start-Sleep 1
        }
    }
    Start-Sleep 5
    $victim = kubectl get pods -n $Ns -l app=cart -o jsonpath='{.items[0].metadata.name}'
    Run "kubectl delete pod -n $Ns $victim" { kubectl delete pod -n $Ns $victim --wait=false } | Out-Null
    Start-Sleep 15
    Run "kubectl get pods -n $Ns -l app=cart   (a new pod replaced it)" { kubectl get pods -n $Ns -l app=cart -o wide } | Out-Null
    Run "kubectl get events -n $Ns   (what the ReplicaSet did)" {
        kubectl get events -n $Ns --sort-by=.lastTimestamp | Select-String 'cart-' | Select-Object -Last 6
    } | Out-Null
    $codes = Receive-Job $job -Wait -AutoRemoveJob
    Run "HTTP status of $Url/api/cart/$User, once a second during the delete" { $codes -join "`n" } | Out-Null
    $ok = @($codes | Where-Object { $_ -match ' 200$' }).Count
    Write-Log "`n$ok of $($codes.Count) requests returned 200." 'Green'
}

Write-Host "`nLogs saved in $logDir" -ForegroundColor Green
