"""Work the pipeline's dead-letter queue (Operator tool, US05).

    uv run python scripts/replay_dlq.py <deployment>                      # list
    uv run python scripts/replay_dlq.py <deployment> --action replay [--run-id ID]
    uv run python scripts/replay_dlq.py <deployment> --action restart [--run-id ID]

list     show every failed run waiting in the DLQ (nothing is consumed)
replay   the right replay for where it failed:
           transform/publish -> resume at transform for the SAME run_id, from raw,
                                without calling EIA again
           extract           -> restart (the raw data is incomplete)
restart  always start a fresh execution with the original input (new run_id)
discard  delete the message (the run is not worth replaying, e.g. bad input)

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


def load_profile_from_dotenv() -> None:
    """Same rule as scripts/aws_env.sh: AWS_PROFILE/AWS_REGION from .env unless
    already set. Nothing else is read from .env (never the EIA key)."""
    env = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".env")
    if not os.path.exists(env):
        return
    for line in open(env, encoding="utf-8"):
        key, _, value = line.strip().partition("=")
        if key == "AWS_PROFILE" and not (
            os.environ.get("AWS_PROFILE") or os.environ.get("AWS_ACCESS_KEY_ID")
        ):
            os.environ["AWS_PROFILE"] = value.strip().strip("\"'")
        elif key == "AWS_REGION" and not os.environ.get("AWS_REGION"):
            os.environ["AWS_REGION"] = value.strip().strip("\"'")


def main() -> int:
    load_profile_from_dotenv()
    ap = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    ap.add_argument("deployment", help="e.g. acme-dev")
    ap.add_argument("--action", choices=["list", "replay", "restart", "discard"], default="list")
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
            if args.action == "discard":
                print(f"discarded {p['run_id']} ({p['error']})")
            else:
                stamp = dt.datetime.now(dt.UTC).strftime("%Y%m%dT%H%M%SZ")
                # replay = transform/publish failed: raw is complete, re-run from it.
                resume = args.action == "replay" and p.get("failed_step") in (
                    "transform",
                    "publish",
                )
                if resume:
                    w = p.get("window") or {}
                    payload = {"run_id": p["run_id"], "resume_from": "transform", **w}
                    name = f"resume-{p['run_id'][:40]}-{stamp}"
                else:  # extract failed (or never started): extract again, new run_id
                    original = p.get("input") or "{}"
                    payload = json.loads(original) if isinstance(original, str) else original
                    name = f"restart-{p['run_id'][:40]}-{stamp}"
                name = name.replace(":", "-")
                arn = sfn.start_execution(
                    stateMachineArn=sm_arn, name=name, input=json.dumps(payload)
                )["executionArn"]
                how = "resumed at transform (same run_id, no EIA calls)" if resume else "restarted"
                print(f"{p['run_id']}: {how} as {name}\n  {arn}")
            sqs.delete_message(QueueUrl=url, ReceiptHandle=m["ReceiptHandle"])
        except Exception as e:  # keep the message, report, continue with the rest
            failures += 1
            print(f"NOT replayed {p['run_id']}: {type(e).__name__}: {e}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
