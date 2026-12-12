"""Order Service: /order

  POST /order                    from Cart: insert PENDING order in RDS, create a Razorpay test order
  GET  /order/<id>               order as JSON (status, payment id, SQS message id, document key)
  GET  /order/<id>/pay           payment page: Razorpay Checkout, or the simulated gateway in mock mode
  POST /order/<id>/mock-pay      mock mode only: plays Razorpay's part, returns a signed payment
  POST /order/<id>/verify        check the payment signature → PAID → message to SQS

Payment modes (env RAZORPAY_MODE):
  ""        real Razorpay Test Mode: create order via the Razorpay API, pay in Razorpay Checkout
  "mock"    SIMULATED gateway (used in this lab: Razorpay required business KYC to issue test keys).
            /mock-pay signs "order_id|payment_id" with HMAC-SHA256 and RAZORPAY_KEY_SECRET exactly as
            Razorpay does, so /verify runs the same signature check either way.
  "offline" local docker-compose tests: no gateway at all, tests sign the payload themselves
  POST /order/<id>/document      upload a file (multipart "file") or generate a receipt → private S3, key in RDS
  GET  /order/<id>/document      look up the key in RDS → presigned S3 URL valid 5 minutes (?redirect=1 to follow)
  GET  /healthz  /readyz
  GET  /metrics                  Prometheus numbers for Grafana (orders, payments, revenue, requests);
                                 not reachable through the ALB

AWS access (S3, SQS) comes from the pod's IAM role via EKS Pod Identity: boto3 finds the credentials
itself, there are no keys in env vars or code.
"""
# Hash functions (SHA-256) for the payment signature.
import hashlib
# HMAC = a "keyed hash": proves a message was signed by someone who knows the secret key.
import hmac
# JSON text <-> Python dicts.
import json
# Read environment variables.
import os
# Random values that are safe for security use (payment IDs in mock mode).
import secrets
# Change where Python looks for modules.
import sys
# Run the Slack message in the background (the customer doesn't wait for it).
import threading
# Current time in UTC, for timestamps.
from datetime import datetime, timezone

# AWS SDK for Python: talks to S3 and SQS.
import boto3
# HTTP client, used to call the real Razorpay API.
import requests
# Flask web framework pieces: abort = stop with an error code; redirect = send the browser elsewhere.
from flask import Flask, abort, jsonify, redirect, render_template, request

# Prometheus: Counter = a number that only goes up (Grafana works out "how many today" from it).
from prometheus_client import Counter

# Let Python import shop_common.py from this file's folder.
sys.path.insert(0, os.path.dirname(__file__))
from shop_common import add_metrics, ensure_schema, make_pool, setup_logging  # noqa: E402

# Logger that tags lines with the pod name.
log = setup_logging("order")
# The web application.
app = Flask(__name__)

# ---- Metrics for the Grafana "application" dashboard ----
# +1 for every order created at checkout.
ORDERS = Counter("shop_orders_total", "Orders created at checkout")
# +1 for every payment attempt; result = "success" (order PAID) or "failed" (declined, bad signature...).
PAYMENTS = Counter("shop_payments_total", "Payment attempts", ["result"])
# + the order's amount in rupees for every successful payment.
REVENUE = Counter("shop_revenue_rupees_total", "Rupees received in successful payments")
# Create both payment lines at 0 now, so Grafana shows 0 instead of "No data".
PAYMENTS.labels("success")
PAYMENTS.labels("failed")

# ---- Settings, all from environment variables set by the Helm chart ----
# AWS region.
REGION = os.environ.get("AWS_REGION", "ap-south-1")
# The SQS queue that "order paid" events go to. Empty = local mode (just log the event).
SQS_QUEUE_URL = os.environ.get("SQS_QUEUE_URL", "")
# The private S3 bucket for order documents.
S3_BUCKET = os.environ.get("S3_BUCKET", "")
# The public web address, e.g. https://shop.omverma.trade (used to build the pay link).
PUBLIC_BASE_URL = os.environ.get("PUBLIC_BASE_URL", "").rstrip("/")
# Razorpay key ID and secret (from the Kubernetes Secret "razorpay", synced from Secrets Manager).
RZP_KEY_ID = os.environ.get("RAZORPAY_KEY_ID", "")
RZP_KEY_SECRET = os.environ.get("RAZORPAY_KEY_SECRET", "")
# Payment mode: "", "mock" or "offline" (see the top of this file).
RZP_MODE = os.environ.get("RAZORPAY_MODE", "")
# Refuse to start with a typo in the mode.
if RZP_MODE not in ("", "mock", "offline"):
    raise SystemExit(f"RAZORPAY_MODE must be empty, mock or offline, not {RZP_MODE!r}")
# Two true/false shortcuts for the mode.
RZP_OFFLINE = RZP_MODE == "offline"
RZP_MOCK = RZP_MODE == "mock"
# Document download links work for 300 seconds (5 minutes).
PRESIGN_SECONDS = 300

# Database connection pool (RDS PostgreSQL).
pool = make_pool()
# AWS clients. boto3 gets temporary credentials from EKS Pod Identity automatically. None if not configured.
sqs = boto3.client("sqs", region_name=REGION) if SQS_QUEUE_URL else None
s3 = boto3.client("s3", region_name=REGION) if S3_BUCKET else None
# Warn in the logs about anything that's switched off.
if not sqs:
    log.warning("SQS_QUEUE_URL not set: order events are logged, not sent (local mode)")
if RZP_OFFLINE:
    log.warning("RAZORPAY_MODE=offline: Razorpay API is not called (local mode)")
if RZP_MOCK:
    log.warning("RAZORPAY_MODE=mock: payments are SIMULATED, Razorpay is not called")
# Without the secret we can't check signatures, so refuse to start (better than accepting fake payments).
if not RZP_OFFLINE and not RZP_KEY_SECRET:
    raise SystemExit("RAZORPAY_KEY_SECRET is required: payment signatures can't be checked without it")


# ---------------- Slack message for every payment ----------------
# Slack "incoming webhook" address of channel #shop-cart (Secret "slack", from Secrets Manager shop/slack).
# Empty = no Slack messages (e.g. locally).
SLACK_WEBHOOK_URL = os.environ.get("SLACK_WEBHOOK_URL", "")

# Why a payment failed, in plain words for people who aren't technical.
FAIL_REASONS = {
    "declined": "the customer's bank declined the card. The order is still open, so the customer can try again.",
    "invalid_signature": "the payment could not be verified (it may have been changed on the way), so it was refused. No money was taken.",
    "wrong_order": "the payment belonged to a different order, so it was refused. No money was taken.",
    "gateway_error": "the payment service could not be reached, so the order was cancelled. No money was taken.",
}


def tell_slack(paid: bool, order_id: int, amount_paise: int, user: str, reason: str = "") -> None:
    """Post "✅ Payment received" or "❌ Payment failed" to Slack. Never slows down or breaks the payment."""
    # Slack is optional: do nothing if no webhook is configured.
    if not SLACK_WEBHOOK_URL:
        return
    # The amount in rupees, e.g. ₹1,098.00
    rupees = f"₹{amount_paise / 100:,.2f}"
    if paid:
        # Green bar, good news.
        title, color, detail = "✅ Payment received", "#2eb67d", "The customer paid and the order is confirmed."
    else:
        # Red bar, with the reason in plain words.
        title, color, detail = "❌ Payment failed", "#e01e5a", "Why: " + FAIL_REASONS.get(reason, reason)
    # The message: title, order details, explanation.
    text = f"*{title}*\nOrder #{order_id}  ·  {rupees}  ·  customer {user}\n{detail}"
    # Be honest that these are test payments while the simulated gateway is used.
    if RZP_MOCK or RZP_OFFLINE:
        text += "\n_Test payment: no real money moved._"
    # Slack "attachment" = the message with a coloured bar on the left. fallback = the phone notification text.
    body = {"attachments": [{"color": color, "fallback": title, "text": text, "mrkdwn_in": ["text"]}]}
    # Send it in the background, so the customer doesn't wait for Slack.
    threading.Thread(target=_post_to_slack, args=(body,), daemon=True).start()


def _post_to_slack(body: dict) -> None:
    """Send one message to the Slack webhook. If Slack is down, only log a warning."""
    try:
        requests.post(SLACK_WEBHOOK_URL, json=body, timeout=5).raise_for_status()
    except requests.RequestException as e:
        log.warning("slack message failed: %s", e)


def sign(rzp_order_id: str, payment_id: str) -> str:
    """Razorpay's payment signature: HMAC-SHA256 of "<order_id>|<payment_id>" with the key secret."""
    # Only someone holding RZP_KEY_SECRET can produce this value, so a correct signature proves the payment is real.
    return hmac.new(RZP_KEY_SECRET.encode(), f"{rzp_order_id}|{payment_id}".encode(), hashlib.sha256).hexdigest()


def get_order(order_id: int) -> dict:
    """Read one order row from RDS, or stop the request with 404 if it doesn't exist."""
    ensure_schema(pool, log)
    with pool.connection() as conn:
        row = conn.execute("SELECT * FROM orders WHERE id = %s", (order_id,)).fetchone()
    if row is None:
        abort(404, description=f"order {order_id} not found")
    return row


def as_json(o: dict) -> dict:
    """Turn an order row into the JSON shape the API returns (dates become text)."""
    return {
        "order_id": o["id"], "user_id": o["user_id"], "status": o["status"], "items": o["items"],
        "amount_paise": o["amount_paise"], "currency": o["currency"],
        "razorpay_order_id": o["razorpay_order_id"], "razorpay_payment_id": o["razorpay_payment_id"],
        "sqs_message_id": o["sqs_message_id"], "document_key": o["document_key"],
        "created_at": o["created_at"].isoformat(), "updated_at": o["updated_at"].isoformat(),
    }


def pay_url(order_id: int) -> str:
    """The payment page's full address, e.g. https://shop.omverma.trade/order/4/pay."""
    # Use the configured public address; otherwise whatever host the request came in on.
    return f"{PUBLIC_BASE_URL or request.host_url.rstrip('/')}/order/{order_id}/pay"


# Any 404 (e.g. from abort above) returns JSON instead of Flask's default HTML page.
@app.errorhandler(404)
def not_found(e):
    return jsonify(error=str(e.description)), 404


# Create an order. Called by the Cart Service at checkout (service to service, inside the cluster).
@app.post("/order")
def create_order():
    # Read the JSON body sent by Cart.
    body = request.get_json(silent=True) or {}
    user, items, amount = body.get("user_id"), body.get("items"), body.get("amount_paise")
    # Validate it.
    if not user or not items or not isinstance(amount, int) or amount <= 0:
        return jsonify(error="user_id, items and a positive amount_paise are required"), 400

    ensure_schema(pool, log)
    # 1. PENDING order first: we have a record even if Razorpay fails.
    with pool.connection() as conn:
        # Insert and get back the new order number (RETURNING id).
        order_id = conn.execute(
            "INSERT INTO orders (user_id, items, amount_paise) VALUES (%s, %s, %s) RETURNING id",
            (user, json.dumps(items), amount),
        ).fetchone()["id"]
    # Count the new order for Grafana.
    ORDERS.inc()
    log.info("order_id=%d status=PENDING user=%s amount_paise=%d", order_id, user, amount)

    # 2. Payment-gateway order: the amount is fixed server-side, the browser can't change it.
    if RZP_OFFLINE:
        # Local tests: a made-up ID.
        rzp_id = f"order_local_{order_id}"
    elif RZP_MOCK:
        # Simulated gateway: a made-up ID with some randomness, e.g. order_mock_4_47609887.
        rzp_id = f"order_mock_{order_id}_{secrets.token_hex(4)}"
    else:
        # Real Razorpay: ask its API to create an order.
        try:
            r = requests.post(
                "https://api.razorpay.com/v1/orders",
                # Log in with the key ID and secret.
                auth=(RZP_KEY_ID, RZP_KEY_SECRET),
                json={"amount": amount, "currency": "INR", "receipt": f"order-{order_id}",
                      "notes": {"order_id": str(order_id), "user_id": user}},
                timeout=10,
            )
            # Turn an HTTP error status into an exception.
            r.raise_for_status()
            rzp_id = r.json()["id"]
        except requests.RequestException as e:
            # Razorpay failed: mark our order FAILED so it isn't left hanging.
            with pool.connection() as conn:
                conn.execute("UPDATE orders SET status='FAILED', updated_at=now() WHERE id=%s", (order_id,))
            # Count it as a failed payment for Grafana (red).
            PAYMENTS.labels("failed").inc()
            log.error("order_id=%d payment=failed reason=gateway_error razorpay create failed: %s", order_id, e)
            # Tell Slack (red).
            tell_slack(False, order_id, amount, user, "gateway_error")
            return jsonify(error="payment provider error", order_id=order_id), 502

    # 3. Save the gateway's order ID on our order.
    with pool.connection() as conn:
        conn.execute("UPDATE orders SET razorpay_order_id=%s, updated_at=now() WHERE id=%s", (rzp_id, order_id))
    log.info("order_id=%d razorpay_order_id=%s created", order_id, rzp_id)
    # Reply 201 Created with the link to the payment page.
    return jsonify(order_id=order_id, status="PENDING", amount_paise=amount,
                   razorpay_order_id=rzp_id, pay_url=pay_url(order_id)), 201


# Read an order as JSON: GET /order/4
@app.get("/order/<int:order_id>")
def read_order(order_id):
    return jsonify(as_json(get_order(order_id)))


# The payment web page: GET /order/4/pay
@app.get("/order/<int:order_id>/pay")
def pay_page(order_id):
    o = get_order(order_id)
    # Fill templates/pay.html with the order and the payment mode.
    return render_template("pay.html", o=o, key_id=RZP_KEY_ID, offline=RZP_OFFLINE, mock=RZP_MOCK)


# The simulated gateway: POST /order/4/mock-pay
@app.post("/order/<int:order_id>/mock-pay")
def mock_pay(order_id):
    """SIMULATED gateway (mock mode only): what Razorpay Checkout hands the browser after a payment.

    {"outcome": "success"} → a payment id + the correct signature.
    {"outcome": "tampered"} → a payment id + a WRONG signature, to show /verify refusing it.
    {"outcome": "declined"} → the bank says no (like Razorpay's payment.failed): 402, no signature.
    """
    # Only exists in mock mode.
    if not RZP_MOCK:
        abort(404, description="mock payments are only available with RAZORPAY_MODE=mock")
    o = get_order(order_id)
    # Can only pay a PENDING order. 409 = "conflict".
    if o["status"] != "PENDING":
        return jsonify(error=f"order {order_id} is {o['status']}, not PENDING"), 409
    # "success", "tampered" or "declined" (default success).
    outcome = (request.get_json(silent=True) or {}).get("outcome", "success")
    # A random payment ID, like Razorpay's pay_XXXX.
    payment_id = f"pay_mock_{secrets.token_hex(7)}"
    if outcome == "declined":
        # The order stays PENDING, so the customer can try again (as with a real declined card).
        # Count it as a failed payment for Grafana (red).
        PAYMENTS.labels("failed").inc()
        log.warning("order_id=%d payment=failed reason=declined payment_id=%s (SIMULATED)", order_id, payment_id)
        # Tell Slack (red).
        tell_slack(False, order_id, o["amount_paise"], o["user_id"], "declined")
        # 402 = "payment required".
        return jsonify(error="card declined by the bank (simulated)", razorpay_payment_id=payment_id), 402
    # The correct signature for this order + payment.
    signature = sign(o["razorpay_order_id"], payment_id)
    if outcome == "tampered":
        # A wrong one: signed for a different payment ID, so /verify must refuse it.
        signature = sign(o["razorpay_order_id"], payment_id + "x")
    log.info("order_id=%d SIMULATED payment outcome=%s payment_id=%s", order_id, outcome, payment_id)
    # The same three fields real Razorpay Checkout returns to the browser.
    return jsonify(razorpay_order_id=o["razorpay_order_id"], razorpay_payment_id=payment_id,
                   razorpay_signature=signature, simulated=True)


# Verify a payment: POST /order/4/verify. The browser sends what the gateway returned.
@app.post("/order/<int:order_id>/verify")
def verify(order_id):
    o = get_order(order_id)
    body = request.get_json(silent=True) or {}
    rzp_order = body.get("razorpay_order_id", "")
    payment_id = body.get("razorpay_payment_id", "")
    signature = body.get("razorpay_signature", "")

    # Already paid: just return it. Idempotent: a double-click doesn't send a second event.
    if o["status"] == "PAID":
        return jsonify(as_json(o))
    # The payment must be for THIS order's gateway order.
    if rzp_order != o["razorpay_order_id"]:
        # Count it as a failed payment for Grafana (red).
        PAYMENTS.labels("failed").inc()
        log.warning("order_id=%d payment=failed reason=wrong_order: razorpay_order_id mismatch", order_id)
        # Tell Slack (red).
        tell_slack(False, order_id, o["amount_paise"], o["user_id"], "wrong_order")
        return jsonify(error="razorpay_order_id does not belong to this order"), 400

    # Razorpay signs "<razorpay_order_id>|<razorpay_payment_id>" with HMAC-SHA256 and our key secret.
    # Same check for real Razorpay and for the simulated gateway.
    # compare_digest compares in constant time, so an attacker can't guess the signature byte by byte.
    if not payment_id or not hmac.compare_digest(sign(rzp_order, payment_id), signature):
        # Count it as a failed payment for Grafana (red).
        PAYMENTS.labels("failed").inc()
        log.warning("order_id=%d payment=failed reason=invalid_signature signature=invalid payment_id=%s", order_id, payment_id)
        # Tell Slack (red).
        tell_slack(False, order_id, o["amount_paise"], o["user_id"], "invalid_signature")
        return jsonify(error="invalid payment signature"), 400

    # Signature is valid: mark the order PAID. "AND status='PENDING'" makes sure only one request wins.
    with pool.connection() as conn:
        updated = conn.execute(
            """UPDATE orders SET status='PAID', razorpay_payment_id=%s, updated_at=now()
               WHERE id=%s AND status='PENDING' RETURNING id""",
            (payment_id, order_id),
        ).fetchone()
    # Another request marked it PAID a moment ago: don't send a second event.
    if not updated:
        return jsonify(as_json(get_order(order_id)))
    # Counted once per order: only the request that flipped PENDING → PAID gets here.
    # Count it as a successful payment for Grafana (green).
    PAYMENTS.labels("success").inc()
    # Add the amount in rupees (paise / 100).
    REVENUE.inc(o["amount_paise"] / 100)
    # Tell Slack (green).
    tell_slack(True, order_id, o["amount_paise"], o["user_id"])
    log.info("order_id=%d payment=success signature=valid status=PAID payment_id=%s amount_paise=%d",
             order_id, payment_id, o["amount_paise"])

    # Build the event the worker will turn into an email.
    event = {"type": "order.paid", "order_id": order_id, "user_id": o["user_id"],
             "amount_paise": o["amount_paise"], "payment_id": payment_id,
             "paid_at": datetime.now(timezone.utc).isoformat()}
    msg_id = None
    if sqs:
        try:
            # Put the event on the SQS queue. The order_id is also attached as a message attribute.
            msg_id = sqs.send_message(
                QueueUrl=SQS_QUEUE_URL, MessageBody=json.dumps(event),
                MessageAttributes={"order_id": {"DataType": "Number", "StringValue": str(order_id)}},
            )["MessageId"]
            # Save the SQS message ID on the order, so you can trace order → queue.
            with pool.connection() as conn:
                conn.execute("UPDATE orders SET sqs_message_id=%s WHERE id=%s", (msg_id, order_id))
            log.info("order_id=%d event sent to SQS sqs_message_id=%s", order_id, msg_id)
        except Exception as e:  # noqa: BLE001 - payment is done; a failed event must not fail the request
            log.error("order_id=%d SQS send failed: %s", order_id, e)
    else:
        # Local mode: no queue, just print the event.
        log.info("order_id=%d event (local, not sent): %s", order_id, json.dumps(event))
    # Return the updated order (status PAID, with the SQS message ID).
    return jsonify(as_json(get_order(order_id)))


# Upload or generate an order document: POST /order/4/document
@app.post("/order/<int:order_id>/document")
def upload_document(order_id):
    o = get_order(order_id)
    if not s3:
        return jsonify(error="S3_BUCKET not configured"), 503
    # A file sent from the web page's form (field name "file"), if any.
    f = request.files.get("file")
    if f and f.filename:
        # Keep only the file's own name (no folders), no spaces, at most 100 characters.
        name = os.path.basename(f.filename).replace(" ", "_")[:100]
        # Read its bytes and its type (e.g. application/pdf).
        data, ctype = f.read(), f.mimetype or "application/octet-stream"
    else:
        # No file sent: generate a plain-text receipt from the order row.
        name, ctype = "receipt.txt", "text/plain; charset=utf-8"
        lines = [f"Shop lab receipt for order {o['id']}", f"User: {o['user_id']}", f"Status: {o['status']}",
                 f"Razorpay payment: {o['razorpay_payment_id'] or '-'}", "", "Items:"]
        # One line per item: "mug x 2  Rs 598.00".
        lines += [f"  {i['sku']} x {i['qty']}  Rs {i['qty'] * i['price_paise'] / 100:.2f}" for i in o["items"]]
        lines += ["", f"Total: Rs {o['amount_paise'] / 100:.2f}", f"Generated: {datetime.now(timezone.utc).isoformat()}"]
        # Join the lines into one text and turn it into bytes.
        data = "\n".join(lines).encode()
    # Refuse anything over 5 MB. 413 = "payload too large".
    if len(data) > 5 * 1024 * 1024:
        return jsonify(error="file larger than 5 MB"), 413

    # The object key (path inside the bucket), e.g. orders/4/receipt.txt.
    key = f"orders/{order_id}/{name}"
    # Upload to the private bucket.
    s3.put_object(Bucket=S3_BUCKET, Key=key, Body=data, ContentType=ctype)
    # Save the key on the order in RDS, so it can be found by order ID later.
    with pool.connection() as conn:
        conn.execute("UPDATE orders SET document_key=%s, updated_at=now() WHERE id=%s", (key, order_id))
    log.info("order_id=%d document uploaded s3://%s/%s bytes=%d", order_id, S3_BUCKET, key, len(data))
    return jsonify(order_id=order_id, document_key=key), 201


# Get a download link for the order document: GET /order/4/document
@app.get("/order/<int:order_id>/document")
def get_document(order_id):
    # 1. Look up the order (and its document key) in RDS.
    o = get_order(order_id)
    if not s3:
        return jsonify(error="S3_BUCKET not configured"), 503
    if not o["document_key"]:
        return jsonify(error=f"order {order_id} has no document yet"), 404
    # 2. Make a "presigned URL": a normal link with a signature in it that lets anyone holding it
    #    download this one file for PRESIGN_SECONDS. The bucket itself stays private.
    url = s3.generate_presigned_url(
        "get_object", Params={"Bucket": S3_BUCKET, "Key": o["document_key"]}, ExpiresIn=PRESIGN_SECONDS
    )
    log.info("order_id=%d document link issued key=%s expires_in=%ds", order_id, o["document_key"], PRESIGN_SECONDS)
    # ?redirect=1 sends the browser straight to the file.
    if request.args.get("redirect"):
        return redirect(url)
    # Otherwise return the link as JSON.
    return jsonify(order_id=order_id, document_key=o["document_key"], url=url, expires_in=PRESIGN_SECONDS)


# Count every request and add the GET /metrics page (shop_common.py).
add_metrics(app, "order")


# Liveness probe: is the process alive?
@app.get("/healthz")
def healthz():
    return "ok"


# Readiness probe: can it serve? (database reachable)
@app.get("/readyz")
def readyz():
    try:
        ensure_schema(pool, log)
        with pool.connection(timeout=3) as conn:
            conn.execute("SELECT 1")
    except Exception as e:  # noqa: BLE001
        log.warning("not ready: %s", e)
        return jsonify(ready=False, error=str(e)), 503
    return jsonify(ready=True)
