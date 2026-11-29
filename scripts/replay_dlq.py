"""Work the pipeline's dead-letter queue (Operator tool, US05).

    uv run python scripts/replay_dlq.py <deployment>                      # list
    uv run python scripts/replay_dlq.py <deployment> --action redrive [--run-id ID]
    uv run python scripts/replay_dlq.py <deployment> --action restart [--run-id ID]

list     show every failed run waiting in the DLQ (nothing is consumed)
redrive  resume the failed execution from the step that failed, reusing the
         steps that succeeded (a transform failure does not re-extract)
restart  start a fresh execution with the original input (new run_id)

A message is deleted only after its replay was accepted by Step Functions.
Fix the cause first: replaying an EiaAuthError before rotating the key, or an
ExtractInputError with the same input, just fails again.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import sys

import boto3


def receive_all(sqs, url: str) -> list[dict]:
    """Read every visible message without consuming it."""
    seen: dict[str, dict] = {}
    while True:
        batch = sqs.receive_message(
            QueueUrl=url,
            MaxNumberOfMessages=10,
            VisibilityTimeout=30,
            WaitTimeSeconds=1,
            MessageAttributeNames=["All"],
        ).get("Messages", [])
        if not batch:
            break
        for m in batch:
            seen.setdefault(m["MessageId"], m)
    for m in seen.values():  # release them again: listing must not hide anything
        sqs.change_message_visibility(
            QueueUrl=url, ReceiptHandle=m["ReceiptHandle"], VisibilityTimeout=0
        )
    return list(seen.values())


def parse(m: dict) -> dict:
    try:
        body = json.loads(m["Body"])
    except ValueError:
        body = {}
    if "run_id" in body:  # from the state machine's Catch
        return {"source": "pipeline", **body}
    # From EventBridge Scheduler: the body is the target input; why is in attributes.
    attrs = {k: v.get("StringValue") for k, v in m.get("MessageAttributes", {}).items()}
    return {
        "source": "scheduler",
        "run_id": "-",
        "failed_step": "start",
        "error": attrs.get("ERROR_CODE", "?"),
        "cause": attrs.get("ERROR_MESSAGE", ""),
        "input": m["Body"],
    }


def main() -> int:
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("deployment", help="e.g. acme-dev")
    ap.add_argument("--action", choices=["list", "redrive", "restart"], default="list")
    ap.add_argument("--run-id", help="only this run")
    args = ap.parse_args()

    region = os.environ.get("AWS_REGION", "us-east-1")
    sqs, sfn = (
        boto3.client("sqs", region_name=region),
        boto3.client("stepfunctions", region_name=region),
    )
    account = boto3.client("sts", region_name=region).get_caller_identity()["Account"]
    url = f"https://sqs.{region}.amazonaws.com/{account}/op-{args.deployment}-dlq"
    sm_arn = f"arn:aws:states:{region}:{account}:stateMachine:op-{args.deployment}-pipeline"

    messages = [(m, parse(m)) for m in receive_all(sqs, url)]
    if args.run_id:
        messages = [(m, p) for m, p in messages if p["run_id"] == args.run_id]
    if not messages:
        print("DLQ is empty" + (f" for run {args.run_id}" if args.run_id else ""))
        return 0

    print(f"{'RUN_ID':<36} {'STEP':<10} {'ERROR':<24} WINDOW")
    for _, p in messages:
        w = p.get("window") or {}
        print(
            f"{p['run_id']:<36} {p['failed_step'] or '-':<10} {p['error'] or '-':<24} "
            f"{w.get('start', '?')}..{w.get('end', '?')}"
        )
    if args.action == "list":
        return 0

    failures = 0
    for m, p in messages:
        try:
            if args.action == "redrive":
                if p["source"] != "pipeline":
                    raise ValueError(
                        "no execution to redrive (it never started): use --action restart"
                    )
                sfn.redrive_execution(executionArn=p["execution_arn"])
                print(f"redrive accepted: {p['run_id']} (resumes at '{p['failed_step']}')")
            else:
                original = p.get("input") or "{}"
                original = original if isinstance(original, str) else json.dumps(original)
                stamp = dt.datetime.now(dt.UTC).strftime("%Y%m%dT%H%M%SZ")
                name = f"replay-{p['run_id'][:40]}-{stamp}".replace(":", "-")
                arn = sfn.start_execution(stateMachineArn=sm_arn, name=name, input=original)[
                    "executionArn"
                ]
                print(f"restarted {p['run_id']} as {name}\n  {arn}")
            sqs.delete_message(QueueUrl=url, ReceiptHandle=m["ReceiptHandle"])
        except Exception as e:  # keep the message, report, continue with the rest
            failures += 1
            print(f"NOT replayed {p['run_id']}: {type(e).__name__}: {e}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
