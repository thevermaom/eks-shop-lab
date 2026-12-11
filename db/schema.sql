-- Shop lab schema. Idempotent: both services run it at start-up under an advisory lock,
-- so a fresh RDS (or local Postgres) gets its tables with no separate migration step.
-- ("Idempotent" = running it twice does the same as running it once.)

-- One row per item in a user's cart. RDS is the source of truth; Redis holds a 60 s copy.
-- IF NOT EXISTS: skip if the table is already there.
CREATE TABLE IF NOT EXISTS cart_items (
    -- Whose cart it is (e.g. "u1").
    user_id     TEXT        NOT NULL,
    -- Which product (e.g. "mug").
    sku         TEXT        NOT NULL,
    -- How many; the database refuses 0 or negative numbers.
    qty         INTEGER     NOT NULL CHECK (qty > 0),
    -- Price of one item in paise (₹299.00 = 29900): whole numbers avoid float rounding errors.
    price_paise INTEGER     NOT NULL CHECK (price_paise >= 0),
    -- When the row last changed; filled in automatically.
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    -- A user can have each product only once (adding again raises qty instead).
    PRIMARY KEY (user_id, sku)
);

-- One row per checkout. PENDING → PAID after the payment signature is verified.
CREATE TABLE IF NOT EXISTS orders (
    -- Order number, counting up automatically (1, 2, 3...).
    id                  BIGSERIAL   PRIMARY KEY,
    -- Who placed the order.
    user_id             TEXT        NOT NULL,
    -- A copy of the cart items at checkout, stored as JSON.
    items               JSONB       NOT NULL,
    -- Total in paise; must be more than 0.
    amount_paise        INTEGER     NOT NULL CHECK (amount_paise > 0),
    -- Currency code.
    currency            TEXT        NOT NULL DEFAULT 'INR',
    -- Order state; only these three values are allowed.
    status              TEXT        NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'PAID', 'FAILED')),
    -- The payment gateway's ID for this order; UNIQUE so two orders can't share one.
    razorpay_order_id   TEXT        UNIQUE,
    -- The gateway's ID for the payment, filled in when it's verified.
    razorpay_payment_id TEXT,
    -- The SQS message sent after payment: lets you trace the order into the queue.
    sqs_message_id      TEXT,
    -- S3 object key of the order document (e.g. orders/4/receipt.txt).
    document_key        TEXT,
    -- When the order was created and last changed.
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);
