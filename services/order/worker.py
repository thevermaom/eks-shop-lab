"""Order worker: SQS order-events → SNS order-notifications (email).

Loop: long-poll SQS (20 s) → for each message publish to SNS → delete the message.
If publishing fails the message is NOT deleted: it reappears after the visibility timeout (30 s),
and after 3 failed receives SQS moves it to the dead-letter queue.

Permissions come from the pod's IAM role (Pod Identity): sqs:ReceiveMessage/DeleteMessage, sns:Publish.
"""
import json
import os
import signal
import sys

import boto3

sys.path.insert(0, os.path.dirname(__file__))
from shop_common import setup_logging  # noqa: E402

log = setup_logging("worker")
REGION = os.environ.get("AWS_REGION", "ap-south-1")
QUEUE_URL = os.environ["SQS_QUEUE_URL"]
TOPIC_ARN = os.environ["SNS_TOPIC_ARN"]

sqs = boto3.client("sqs", region_name=REGION)
sns = boto3.client("sns", region_name=REGION)

running = True


def stop(signum, _frame):
    # Kubernetes sends SIGTERM before killing the pod: finish the current batch, then exit.
    global running
    log.info("signal %d received, stopping after this poll", signum)
    running = False


signal.signal(signal.SIGTERM, stop)
signal.signal(signal.SIGINT, stop)


def handle(msg: dict) -> None:
    event = json.loads(msg["Body"])
    order_id = event["order_id"]
    receive_count = msg.get("Attributes", {}).get("ApproximateReceiveCount", "?")
    log.info("order_id=%s received from SQS sqs_message_id=%s receive_count=%s", order_id, msg["MessageId"], receive_count)
    amount = event["amount_paise"] / 100
    text = (
        f"Your order {order_id} is confirmed.\n\n"
        f"Amount paid: Rs {amount:.2f}\n"
        f"Razorpay payment: {event['payment_id']}\n"
        f"Paid at: {event['paid_at']}\n\n"
        f"Shop lab (Razorpay Test Mode, no real money moved)."
    )
    res = sns.publish(
        TopicArn=TOPIC_ARN,
        Subject=f"Order {order_id} confirmed",
        Message=text,
        MessageAttributes={"order_id": {"DataType": "Number", "StringValue": str(order_id)}},
    )
    log.info("order_id=%s published to SNS sns_message_id=%s", order_id, res["MessageId"])


def main() -> None:
    log.info("worker started queue=%s topic=%s", QUEUE_URL, TOPIC_ARN)
    while running:
        resp = sqs.receive_message(
            QueueUrl=QUEUE_URL, MaxNumberOfMessages=10, WaitTimeSeconds=20,
            AttributeNames=["ApproximateReceiveCount"], MessageAttributeNames=["All"],
        )
        for msg in resp.get("Messages", []):
            try:
                handle(msg)
            except Exception as e:  # noqa: BLE001 - leave it on the queue; SQS retries, then DLQ
                log.error("sqs_message_id=%s failed, will retry: %s", msg["MessageId"], e)
                continue
            sqs.delete_message(QueueUrl=QUEUE_URL, ReceiptHandle=msg["ReceiptHandle"])
            log.info("sqs_message_id=%s deleted from queue", msg["MessageId"])
    log.info("worker stopped")


if __name__ == "__main__":
    main()
