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

Caching pattern: cache-aside with write-through on change. RDS is the source of truth; Redis holds a
copy for CART_TTL seconds. Lose Redis, lose nothing.
"""
import json
import os
import sys

import redis
import requests
from flask import Flask, jsonify, render_template, request

sys.path.insert(0, os.path.dirname(__file__))
from shop_common import ensure_schema, make_pool, setup_logging  # noqa: E402

log = setup_logging("cart")
app = Flask(__name__)

CART_TTL = int(os.environ.get("CART_TTL", "60"))
# Kubernetes DNS name of the Order Service's ClusterIP: <service>.<namespace>.svc.cluster.local
ORDER_URL = os.environ.get("ORDER_URL", "http://order-service.shop.svc.cluster.local")

# Prices in paise (₹499.00 = 49900). A real shop would have a catalog service.
CATALOG = {
    "book": {"name": "Kubernetes book", "price_paise": 49900},
    "mug": {"name": "Coffee mug", "price_paise": 29900},
    "tshirt": {"name": "T-shirt", "price_paise": 79900},
}

pool = make_pool()
# rediss:// in AWS (ElastiCache with TLS), redis:// locally.
cache = redis.Redis.from_url(os.environ["REDIS_URL"], socket_timeout=2, socket_connect_timeout=2, decode_responses=True)


def key(user: str) -> str:
    return f"cart:{user}"


def load_from_db(user: str) -> dict:
    ensure_schema(pool, log)
    with pool.connection() as conn:
        rows = conn.execute(
            "SELECT sku, qty, price_paise FROM cart_items WHERE user_id = %s ORDER BY sku", (user,)
        ).fetchall()
    items = [dict(r) for r in rows]
    return {"user": user, "items": items, "total_paise": sum(i["qty"] * i["price_paise"] for i in items)}


def refill(user: str, cart: dict) -> None:
    """SETEX: store the cart with a TTL. A Redis failure is logged, never fatal: RDS still answers."""
    try:
        cache.setex(key(user), CART_TTL, json.dumps(cart))
    except redis.RedisError as e:
        log.warning("redis write failed key=%s error=%s", key(user), e)


def get_cart(user: str) -> dict:
    try:
        cached = cache.get(key(user))
    except redis.RedisError as e:
        log.warning("redis read failed key=%s error=%s", key(user), e)
        cached = None
    if cached is not None:
        try:
            ttl_left = cache.ttl(key(user))
        except redis.RedisError:
            ttl_left = None
        log.info("CACHE HIT key=%s ttl_left=%s", key(user), ttl_left)
        return {**json.loads(cached), "source": "redis", "ttl_left": ttl_left}
    cart = load_from_db(user)
    refill(user, cart)
    log.info("CACHE MISS key=%s loaded_from=rds items=%d refilled_ttl=%d", key(user), len(cart["items"]), CART_TTL)
    return {**cart, "source": "rds", "ttl_left": CART_TTL}


def changed(user: str, status: int = 200):
    """After any write to RDS: refresh Redis from RDS and return the new cart."""
    cart = load_from_db(user)
    refill(user, cart)
    return jsonify({**cart, "source": "rds", "ttl_left": CART_TTL}), status


@app.get("/api/cart")
@app.get("/api/cart/")
def page():
    return render_template("index.html", catalog=CATALOG, ttl=CART_TTL)


@app.get("/api/cart/<user>")
def read_cart(user):
    return jsonify(get_cart(user))


@app.post("/api/cart/<user>/items")
def add_item(user):
    body = request.get_json(silent=True) or {}
    sku, qty = body.get("sku"), body.get("qty", 1)
    if sku not in CATALOG:
        return jsonify(error=f"unknown sku, try one of {sorted(CATALOG)}"), 400
    if not isinstance(qty, int) or not 1 <= qty <= 99:
        return jsonify(error="qty must be a whole number from 1 to 99"), 400
    ensure_schema(pool, log)
    with pool.connection() as conn:  # 1. RDS first: it is the source of truth
        conn.execute(
            """INSERT INTO cart_items (user_id, sku, qty, price_paise) VALUES (%s, %s, %s, %s)
               ON CONFLICT (user_id, sku) DO UPDATE SET qty = cart_items.qty + EXCLUDED.qty, updated_at = now()""",
            (user, sku, qty, CATALOG[sku]["price_paise"]),
        )
    log.info("item added user=%s sku=%s qty=%d written=rds cached=redis ttl=%d", user, sku, qty, CART_TTL)
    return changed(user, 201)  # 2. then refresh the cache from what RDS now holds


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
            conn.execute("DELETE FROM cart_items WHERE user_id = %s AND sku = %s", (user, sku))
        else:
            conn.execute(
                """INSERT INTO cart_items (user_id, sku, qty, price_paise) VALUES (%s, %s, %s, %s)
                   ON CONFLICT (user_id, sku) DO UPDATE SET qty = EXCLUDED.qty, updated_at = now()""",
                (user, sku, qty, CATALOG[sku]["price_paise"]),
            )
    log.info("qty set user=%s sku=%s qty=%d written=rds", user, sku, qty)
    return changed(user)


@app.delete("/api/cart/<user>/items/<sku>")
def remove_item(user, sku):
    ensure_schema(pool, log)
    with pool.connection() as conn:
        conn.execute("DELETE FROM cart_items WHERE user_id = %s AND sku = %s", (user, sku))
    log.info("item removed user=%s sku=%s written=rds", user, sku)
    return changed(user)


@app.delete("/api/cart/<user>")
def clear_cart(user):
    ensure_schema(pool, log)
    with pool.connection() as conn:
        conn.execute("DELETE FROM cart_items WHERE user_id = %s", (user,))
    log.info("cart cleared user=%s written=rds", user)
    return changed(user)


@app.post("/api/cart/<user>/checkout")
def checkout(user):
    cart = load_from_db(user)  # always price the order from RDS, never from a cache copy
    if not cart["items"]:
        return jsonify(error="cart is empty"), 400
    url = f"{ORDER_URL}/order"
    log.info("checkout user=%s calling %s amount_paise=%d", user, url, cart["total_paise"])
    try:
        r = requests.post(
            url,
            json={"user_id": user, "items": cart["items"], "amount_paise": cart["total_paise"]},
            timeout=10,
        )
    except requests.RequestException as e:
        log.error("order service unreachable url=%s error=%s", url, e)
        return jsonify(error="order service unreachable", detail=str(e)), 502
    if r.status_code != 201:
        log.error("order service refused status=%d body=%s", r.status_code, r.text[:300])
        return jsonify(error="order service error", status=r.status_code, detail=r.text[:300]), 502
    order = r.json()
    with pool.connection() as conn:  # the items now live in the order; empty the cart
        conn.execute("DELETE FROM cart_items WHERE user_id = %s", (user,))
    try:
        cache.delete(key(user))
    except redis.RedisError:
        pass
    log.info("checkout done user=%s order_id=%s", user, order["order_id"])
    return jsonify(order), 201


@app.get("/healthz")
def healthz():
    return "ok"  # process is alive; nothing external, so a DB outage never restarts pods


@app.get("/readyz")
def readyz():
    """Ready = can serve: RDS answers and Redis answers. Not ready → removed from the ALB, not restarted."""
    try:
        ensure_schema(pool, log)
        with pool.connection(timeout=3) as conn:
            conn.execute("SELECT 1")
        cache.ping()
    except Exception as e:  # noqa: BLE001 - any failure means not ready
        log.warning("not ready: %s", e)
        return jsonify(ready=False, error=str(e)), 503
    return jsonify(ready=True)
