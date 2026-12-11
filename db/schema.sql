-- Shop lab schema. Idempotent: both services run it at start-up under an advisory lock,
-- so a fresh RDS (or local Postgres) gets its tables with no separate migration step.

-- One row per item in a user's cart. RDS is the source of truth; Redis holds a 60 s copy.
CREATE TABLE IF NOT EXISTS cart_items (
    user_id     TEXT        NOT NULL,
    sku         TEXT        NOT NULL,
    qty         INTEGER     NOT NULL CHECK (qty > 0),
    price_paise INTEGER     NOT NULL CHECK (price_paise >= 0),   -- money in paise: no float rounding
    updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, sku)
);

-- One row per checkout. PENDING → PAID after the Razorpay signature is verified.
CREATE TABLE IF NOT EXISTS orders (
    id                  BIGSERIAL   PRIMARY KEY,
    user_id             TEXT        NOT NULL,
    items               JSONB       NOT NULL,
    amount_paise        INTEGER     NOT NULL CHECK (amount_paise > 0),
    currency            TEXT        NOT NULL DEFAULT 'INR',
    status              TEXT        NOT NULL DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'PAID', 'FAILED')),
    razorpay_order_id   TEXT        UNIQUE,
    razorpay_payment_id TEXT,
    sqs_message_id      TEXT,        -- the SQS message sent after payment: lets you trace the order into the queue
    document_key        TEXT,        -- S3 object key of the order document
    created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at          TIMESTAMPTZ NOT NULL DEFAULT now()
);
