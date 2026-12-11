"""Order worker: SQS order-events → SNS order-notifications (email).

Loop: long-poll SQS (20 s) → for each message publish to SNS → delete the message.
If publishing fails the message is NOT deleted: it reappears after the visibility timeout (30 s),
and after 3 failed receives SQS moves it to the dead-letter queue.

Permissions come from the pod's IAM role (Pod Identity): sqs:ReceiveMessage/DeleteMessage, sns:Publish.
"""
# JSON text <-> Python dicts.
import json
# Read environment variables.
import os
# Catch the "please stop" signal Kubernetes sends.
import signal
# Change where Python looks for modules.
import sys

# AWS SDK: talks to SQS and SNS.
import boto3

# Let Python import shop_common.py from this file's folder.
sys.path.insert(0, os.path.dirname(__file__))
from shop_common import setup_logging  # noqa: E402

# Logger tagged with the pod name.
log = setup_logging("worker")
# Settings from environment variables (set by the Helm chart). [...] means "required": crash if missing.
REGION = os.environ.get("AWS_REGION", "ap-south-1")
QUEUE_URL = os.environ["SQS_QUEUE_URL"]
TOPIC_ARN = os.environ["SNS_TOPIC_ARN"]

# AWS clients; credentials come from Pod Identity automatically.
sqs = boto3.client("sqs", region_name=REGION)
sns = boto3.client("sns", region_name=REGION)

# The main loop keeps going while this is True.
running = True


def stop(signum, _frame):
    """Kubernetes sends SIGTERM before killing the pod: finish the current batch, then exit."""
    global running
    log.info("signal %d received, stopping after this poll", signum)
    running = False


# Call stop() on SIGTERM (Kubernetes) and SIGINT (Ctrl+C when run by hand).
signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def handle(msg: dict) -> None:
    """Turn one SQS message into one email (via SNS)."""
    # The message body is the JSON event the order service sent.
    event = json.loads(msg["Body"])
    order_id = event["order_id"]
    # How many times this message has been received (more than 1 means earlier tries failed).
    receive_count = msg.get("Attributes", {}).get("ApproximateReceiveCount", "?")
    log.info("order_id=%s received from SQS sqs_message_id=%s receive_count=%s", order_id, msg["MessageId"], receive_count)
    # Paise → rupees.
    amount = event["amount_paise"] / 100
    # The email body.
    text = (
        f"Your order {order_id} is confirmed.\n\n"
        f"Amount paid: Rs {amount:.2f}\n"
        f"Razorpay payment: {event['payment_id']}\n"
        f"Paid at: {event['paid_at']}\n\n"
        f"Shop lab (Razorpay Test Mode, no real money moved)."
    )
    # Publish to the SNS topic; SNS emails every confirmed subscriber.
    res = sns.publish(
        TopicArn=TOPIC_ARN,
        # Email subject line.
        Subject=f"Order {order_id} confirmed",
        Message=text,
        MessageAttributes={"order_id": {"DataType": "Number", "StringValue": str(order_id)}},
    )
    log.info("order_id=%s published to SNS sns_message_id=%s", order_id, res["MessageId"])


def main() -> None:
    log.info("worker started queue=%s topic=%s", QUEUE_URL, TOPIC_ARN)
    # Repeat until Kubernetes asks us to stop.
    while running:
        # Ask SQS for up to 10 messages, waiting up to 20 s if the queue is empty (long polling).
        resp = sqs.receive_message(
            QueueUrl=QUEUE_URL, MaxNumberOfMessages=10, WaitTimeSeconds=20,
            AttributeNames=["ApproximateReceiveCount"], MessageAttributeNames=["All"],
        )
        # Handle each message received (none if the wait timed out).
        for msg in resp.get("Messages", []):
            try:
                handle(msg)
            except Exception as e:  # noqa: BLE001 - leave it on the queue; SQS retries, then DLQ
                # Don't delete it: SQS will offer it again after 30 s, and after 3 tries move it to the DLQ.
                log.error("sqs_message_id=%s failed, will retry: %s", msg["MessageId"], e)
                continue
            # Success: delete it so it's never processed twice.
            sqs.delete_message(QueueUrl=QUEUE_URL, ReceiptHandle=msg["ReceiptHandle"])
            log.info("sqs_message_id=%s deleted from queue", msg["MessageId"])
    log.info("worker stopped")


# Run main() only when started as a program (python worker.py), not when imported.
if __name__ == "__main__":
    main()
