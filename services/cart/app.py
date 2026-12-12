"""Cart Service: /api/cart

  GET    /api/cart                      small web page to try the flow in a browser
  GET    /api/cart/<user>               cart: Redis first (CACHE HIT), else RDS (CACHE MISS) + refill
                                        on a hit, ttl_left = seconds until the Redis copy expires
  POST   /api/cart/<user>/items         {"sku": "book", "qty": 1}  add to the quantity; write RDS, then refresh Redis
  PUT    /api/cart/<user>/items/<sku>   {"qty": 3}  set the quantity (0 removes the item)
  DELETE /api/cart/<user>/items/<sku>   remove an item
  DELETE /api/cart/<user>               empty the cart
  POST   /api/cart/<user>/checkout      call Order Service by its in-cluster DNS name, then empty the cart
  GET    /healthz  /readyz              liveness / readiness (readiness checks RDS + Redis)
  GET    /metrics                       Prometheus numbers for Grafana (active users, requests);
                                        not reachable through the ALB

Caching pattern: cache-aside with write-through on change. RDS is the source of truth; Redis holds a
copy for CART_TTL seconds. Lose Redis, lose nothing.
"""
# Turn Python dicts into JSON text and back (Redis stores text).
import json
# Read settings from environment variables.
import os
# Lets us change where Python looks for modules.
import sys
# Current time as seconds since 1970 (the "last seen" score of an active user).
import time

# Redis client library.
import redis
# Prometheus: Gauge = a number that can go up and down (the active-user count).
from prometheus_client import Gauge
# HTTP client, used to call the Order Service.
import requests
# Flask: the small web framework. jsonify = build a JSON response; render_template = fill in an HTML file;
# request = the incoming request (body, headers).
from flask import Flask, jsonify, render_template, request

# Look for modules in this file's folder too, so shop_common.py (copied next to app.py) can be imported.
sys.path.insert(0, os.path.dirname(__file__))
from shop_common import add_metrics, ensure_schema, make_pool, setup_logging  # noqa: E402

# Logger that prints lines tagged with the pod name.
log = setup_logging("cart")
# The web application object; @app.get / @app.post below attach URLs to functions.
app = Flask(__name__)

# How long (seconds) a cart copy stays in Redis before it expires. Set in the Helm ConfigMap.
CART_TTL = int(os.environ.get("CART_TTL", "60"))
# Kubernetes DNS name of the Order Service's ClusterIP: <service>.<namespace>.svc.cluster.local
ORDER_URL = os.environ.get("ORDER_URL", "http://order-service.shop.svc.cluster.local")

# The products for sale. Prices in paise (₹499.00 = 49900). A real shop would have a catalog service.
CATALOG = {
    "book": {"name": "Kubernetes book", "price_paise": 49900},
    "mug": {"name": "Coffee mug", "price_paise": 29900},
    "tshirt": {"name": "T-shirt", "price_paise": 79900},
}

# Database connection pool (to RDS PostgreSQL).
pool = make_pool()
# Redis connection. rediss:// in AWS (ElastiCache with TLS), redis:// locally.
# Time out after 2 s so a slow Redis never hangs a request; decode_responses = get text, not bytes.
cache = redis.Redis.from_url(os.environ["REDIS_URL"], socket_timeout=2, socket_connect_timeout=2, decode_responses=True)


def key(user: str) -> str:
    """The Redis key holding a user's cart, e.g. cart:u1."""
    return f"cart:{user}"


def load_from_db(user: str) -> dict:
    """Read a user's cart from RDS (the source of truth)."""
    # Make sure the tables exist (only does work the first time).
    ensure_schema(pool, log)
    # Borrow a database connection...
    with pool.connection() as conn:
        # ...and fetch this user's items. %s is a placeholder: psycopg fills it safely (no SQL injection).
        rows = conn.execute(
            "SELECT sku, qty, price_paise FROM cart_items WHERE user_id = %s ORDER BY sku", (user,)
        ).fetchall()
    # Turn rows into plain dicts.
    items = [dict(r) for r in rows]
    # Return the cart with its total (quantity × price, added up).
    return {"user": user, "items": items, "total_paise": sum(i["qty"] * i["price_paise"] for i in items)}


def refill(user: str, cart: dict) -> None:
    """SETEX: store the cart with a TTL. A Redis failure is logged, never fatal: RDS still answers."""
    try:
        # SETEX = set the key AND an expiry time in one step. After CART_TTL seconds Redis deletes it.
        cache.setex(key(user), CART_TTL, json.dumps(cart))
    except redis.RedisError as e:
        # Redis down? Just log it; the user still gets their cart from RDS.
        log.warning("redis write failed key=%s error=%s", key(user), e)


def get_cart(user: str) -> dict:
    """Cache-aside read: try Redis first, fall back to RDS and refill Redis."""
    try:
        # 1. Ask Redis. Returns None if the key doesn't exist (never cached, or expired).
        cached = cache.get(key(user))
    except redis.RedisError as e:
        # Redis unreachable: treat it as a miss.
        log.warning("redis read failed key=%s error=%s", key(user), e)
        cached = None
    # 2a. CACHE HIT: Redis had it.
    if cached is not None:
        try:
            # How many seconds until this copy expires (shown on the web page).
            ttl_left = cache.ttl(key(user))
        except redis.RedisError:
            ttl_left = None
        log.info("CACHE HIT key=%s ttl_left=%s", key(user), ttl_left)
        # Return the cached cart, labelled source=redis so you can see where it came from.
        return {**json.loads(cached), "source": "redis", "ttl_left": ttl_left}
    # 2b. CACHE MISS: read from RDS...
    cart = load_from_db(user)
    # ...and put it back in Redis for next time.
    refill(user, cart)
    log.info("CACHE MISS key=%s loaded_from=rds items=%d refilled_ttl=%d", key(user), len(cart["items"]), CART_TTL)
    # Labelled source=rds.
    return {**cart, "source": "rds", "ttl_left": CART_TTL}


def changed(user: str, status: int = 200):
    """After any write to RDS: refresh Redis from RDS and return the new cart."""
    # Read the fresh cart from the database...
    cart = load_from_db(user)
    # ...overwrite the Redis copy so it's never stale...
    refill(user, cart)
    # ...and send it back as JSON with the given HTTP status (200 OK or 201 Created).
    return jsonify({**cart, "source": "rds", "ttl_left": CART_TTL}), status


# The web page. Both /api/cart and /api/cart/ show it.
@app.get("/api/cart")
@app.get("/api/cart/")
def page():
    # Fill templates/index.html with the product list and the cache time.
    return render_template("index.html", catalog=CATALOG, ttl=CART_TTL)


# Read a cart: GET /api/cart/u1
@app.get("/api/cart/<user>")
def read_cart(user):
    return jsonify(get_cart(user))


# Add an item: POST /api/cart/u1/items  with body {"sku": "mug", "qty": 1}
@app.post("/api/cart/<user>/items")
def add_item(user):
    # Parse the JSON body; {} if it's missing or not JSON.
    body = request.get_json(silent=True) or {}
    # Take sku and qty (qty defaults to 1).
    sku, qty = body.get("sku"), body.get("qty", 1)
    # Reject products we don't sell. 400 = "bad request".
    if sku not in CATALOG:
        return jsonify(error=f"unknown sku, try one of {sorted(CATALOG)}"), 400
    # Reject silly quantities.
    if not isinstance(qty, int) or not 1 <= qty <= 99:
        return jsonify(error="qty must be a whole number from 1 to 99"), 400
    ensure_schema(pool, log)
    # 1. RDS first: it is the source of truth.
    with pool.connection() as conn:
        # Insert the item; if the user already has it (same user_id + sku), add to the quantity instead.
        conn.execute(
            """INSERT INTO cart_items (user_id, sku, qty, price_paise) VALUES (%s, %s, %s, %s)
               ON CONFLICT (user_id, sku) DO UPDATE SET qty = cart_items.qty + EXCLUDED.qty, updated_at = now()""",
            (user, sku, qty, CATALOG[sku]["price_paise"]),
        )
    log.info("item added user=%s sku=%s qty=%d written=rds cached=redis ttl=%d", user, sku, qty, CART_TTL)
    # 2. Then refresh the cache from what RDS now holds. 201 = "created".
    return changed(user, 201)


# Set a quantity: PUT /api/cart/u1/items/mug  with body {"qty": 3}. qty 0 removes the item.
@app.put("/api/cart/<user>/items/<sku>")
def set_qty(user, sku):
    qty = (request.get_json(silent=True) or {}).get("qty")
    if sku not in CATALOG:
        return jsonify(error="unknown sku"), 400
    if not isinstance(qty, int) or not 0 <= qty <= 99:
        return jsonify(error="qty must be a whole number from 0 to 99"), 400
    ensure_schema(pool, log)
    with pool.connection() as conn:
        if qty == 0:
            # 0 means "remove it".
            conn.execute("DELETE FROM cart_items WHERE user_id = %s AND sku = %s", (user, sku))
        else:
            # Insert, or replace the quantity if it's already there (not add to it).
            conn.execute(
                """INSERT INTO cart_items (user_id, sku, qty, price_paise) VALUES (%s, %s, %s, %s)
                   ON CONFLICT (user_id, sku) DO UPDATE SET qty = EXCLUDED.qty, updated_at = now()""",
                (user, sku, qty, CATALOG[sku]["price_paise"]),
            )
    log.info("qty set user=%s sku=%s qty=%d written=rds", user, sku, qty)
    return changed(user)


# Remove one item: DELETE /api/cart/u1/items/mug
@app.delete("/api/cart/<user>/items/<sku>")
def remove_item(user, sku):
    ensure_schema(pool, log)
    with pool.connection() as conn:
        conn.execute("DELETE FROM cart_items WHERE user_id = %s AND sku = %s", (user, sku))
    log.info("item removed user=%s sku=%s written=rds", user, sku)
    return changed(user)


# Empty the whole cart: DELETE /api/cart/u1
@app.delete("/api/cart/<user>")
def clear_cart(user):
    ensure_schema(pool, log)
    with pool.connection() as conn:
        conn.execute("DELETE FROM cart_items WHERE user_id = %s", (user,))
    log.info("cart cleared user=%s written=rds", user)
    return changed(user)


# Checkout: POST /api/cart/u1/checkout. Cart → Order service-to-service call.
@app.post("/api/cart/<user>/checkout")
def checkout(user):
    # Always price the order from RDS, never from a cache copy.
    cart = load_from_db(user)
    if not cart["items"]:
        return jsonify(error="cart is empty"), 400
    # http://order-service.shop.svc.cluster.local/order: CoreDNS turns this name into the Service's ClusterIP.
    url = f"{ORDER_URL}/order"
    log.info("checkout user=%s calling %s amount_paise=%d", user, url, cart["total_paise"])
    try:
        # Ask the Order Service to create a PENDING order. Give up after 10 s.
        r = requests.post(
            url,
            json={"user_id": user, "items": cart["items"], "amount_paise": cart["total_paise"]},
            timeout=10,
        )
    except requests.RequestException as e:
        # Couldn't connect at all. 502 = "bad gateway" (a service behind us failed).
        log.error("order service unreachable url=%s error=%s", url, e)
        return jsonify(error="order service unreachable", detail=str(e)), 502
    # Order Service answered, but not with 201 Created.
    if r.status_code != 201:
        log.error("order service refused status=%d body=%s", r.status_code, r.text[:300])
        return jsonify(error="order service error", status=r.status_code, detail=r.text[:300]), 502
    # The new order: order_id, status, pay_url...
    order = r.json()
    # The items now live in the order; empty the cart in RDS...
    with pool.connection() as conn:
        conn.execute("DELETE FROM cart_items WHERE user_id = %s", (user,))
    # ...and drop the Redis copy.
    try:
        cache.delete(key(user))
    except redis.RedisError:
        pass
    log.info("checkout done user=%s order_id=%s", user, order["order_id"])
    # Hand the order (with its pay_url) back to the browser, which then opens the payment page.
    return jsonify(order), 201


# ---------------- Active users (for Grafana) ----------------
# Redis keeps a "sorted set": user id → the time we last saw them. It lives in Redis (not in the pod),
# so both cart pods share it.
ACTIVE_KEY = "shop:active_users"
# A user counts as active if we saw them in the last 15 minutes.
ACTIVE_SECONDS = 15 * 60


# Runs before every request. For /api/cart/<user>/... it notes "this user is active now".
@app.before_request
def mark_active():
    # The <user> part of the URL, if this route has one (the plain web page /api/cart has none).
    user = (request.view_args or {}).get("user")
    if user:
        try:
            # ZADD: store the user with "now" as their time (or move their time forward).
            cache.zadd(ACTIVE_KEY, {user: time.time()})
        except redis.RedisError:
            # Redis down: the cart still works, only this visit isn't counted.
            pass


def count_active_users() -> float:
    """How many users were seen in the last 15 minutes. Called each time Alloy reads /metrics."""
    try:
        # Delete users older than 15 minutes, so the set stays small...
        cache.zremrangebyscore(ACTIVE_KEY, 0, time.time() - ACTIVE_SECONDS)
        # ...then the number left is the number of active users.
        return cache.zcard(ACTIVE_KEY)
    except redis.RedisError:
        # Redis down: "not a number" → Grafana shows a gap instead of a wrong 0.
        return float("nan")


# A Gauge is a number that can go up and down. set_function: work it out at the moment /metrics is read.
ACTIVE_USERS = Gauge("shop_active_users", "Users who used their cart in the last 15 minutes")
ACTIVE_USERS.set_function(count_active_users)

# Count every request and add the GET /metrics page (shop_common.py).
add_metrics(app, "cart")


# Liveness probe: Kubernetes restarts the pod if this stops answering.
@app.get("/healthz")
def healthz():
    # Process is alive; checks nothing external, so a DB outage never restarts pods.
    return "ok"


# Readiness probe: Kubernetes and the ALB only send traffic to the pod while this returns 200.
@app.get("/readyz")
def readyz():
    """Ready = can serve: RDS answers and Redis answers. Not ready → removed from the ALB, not restarted."""
    try:
        ensure_schema(pool, log)
        # Can we run a trivial query on RDS within 3 seconds?
        with pool.connection(timeout=3) as conn:
            conn.execute("SELECT 1")
        # Does Redis answer?
        cache.ping()
    except Exception as e:  # noqa: BLE001 - any failure means not ready
        log.warning("not ready: %s", e)
        # 503 = "service unavailable".
        return jsonify(ready=False, error=str(e)), 503
    return jsonify(ready=True)
