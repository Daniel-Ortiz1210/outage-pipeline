"""Extract stage: one invocation per route.

Input  (from Step Functions, or a manual invoke):
    {"run_id": "...", "route": "us|facility|generator",
     "start": "YYYY-MM-DD", "end": "YYYY-MM-DD"}      # start/end optional
Output:
    {"run_id", "route", "start", "end", "pages", "rows_stored", "api_total",
     "raw_prefix"}

Raw zone layout (immutable, one prefix per run):
    route=<route>/run_id=<run_id>/page=00001.json   body exactly as received
    route=<route>/run_id=<run_id>/_manifest.json    counts + reconciliation (latest attempt)
"""

from __future__ import annotations

import base64
import datetime as dt
import hashlib
import json
import os
import re
from dataclasses import dataclass
from typing import Any

from botocore.exceptions import ClientError

from .common.eia import MAX_PAGE_SIZE, EiaClient
from .common.metrics import emit
from .common.routes import ROUTES, Route

RUN_ID_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,80}$")  # becomes part of an S3 key
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


class ExtractInputError(ValueError):
    """Bad event: unknown route, malformed run_id or dates. Not retryable."""


class ReconciliationError(Exception):
    """Rows stored don't add up to what the API reported. Fails the run."""


class RawConflictError(Exception):
    """A raw object already exists with different content. Raw is immutable."""


# --------------------------------------------------------------- raw store
@dataclass
class RawStore:
    s3: Any  # boto3 S3 client
    bucket: str

    def put_immutable(self, key: str, body: bytes) -> str:
        """Write once. Returns "created", or "identical" on a retried write.

        S3 conditional write (If-None-Match: *) refuses to overwrite. A retried
        invocation of the same run may hit an existing key: if the content is
        byte-identical (SHA-256, which unlike the ETag also works with SSE-KMS)
        the write is idempotent; otherwise raw would change, so we fail loudly.
        """
        checksum = base64.b64encode(hashlib.sha256(body).digest()).decode()
        try:
            self.s3.put_object(
                Bucket=self.bucket,
                Key=key,
                Body=body,
                ContentType="application/json",
                IfNoneMatch="*",
                ChecksumSHA256=checksum,
            )
            return "created"
        except ClientError as e:
            code = e.response.get("Error", {}).get("Code")
            if code not in ("PreconditionFailed", "ConditionalRequestConflict"):
                raise
        existing = self.s3.head_object(Bucket=self.bucket, Key=key, ChecksumMode="ENABLED")
        if existing.get("ChecksumSHA256") == checksum:
            return "identical"
        raise RawConflictError(f"s3://{self.bucket}/{key} exists with different content")

    def put_metadata(self, key: str, body: bytes) -> None:
        """Overwritable: the manifest describes the latest attempt of a run
        (timestamps and request ids differ per attempt). Bucket versioning
        keeps the previous ones."""
        self.s3.put_object(Bucket=self.bucket, Key=key, Body=body, ContentType="application/json")


# ---------------------------------------------------------- reconciliation
def reconcile(route: Route, rows_stored: int, distinct_keys: int, api_total: int | None) -> dict:
    """Route-aware check. Always returns both numbers; raises on mismatch."""
    result = {
        "rows_stored": rows_stored,
        "api_total": api_total,
        "distinct_natural_keys": distinct_keys,
        "rule": "rows == api_total" if route.total_is_reliable else "rows <= api_total",
    }
    problems = []
    if distinct_keys != rows_stored:
        # Duplicates across pages mean the result set shifted while paginating.
        problems.append(f"{rows_stored - distinct_keys} duplicate natural keys")
    if api_total is None:
        problems.append("API returned no total")
    elif route.total_is_reliable and rows_stored != api_total:
        problems.append(f"stored {rows_stored} rows but API reported {api_total}")
    elif not route.total_is_reliable and rows_stored > api_total:
        # facility's total is inflated (docs/eia-api.md); more rows than it
        # would still be impossible.
        problems.append(f"stored {rows_stored} rows, more than API total {api_total}")
    result["reconciled"] = not problems
    result["problems"] = problems
    return result


# -------------------------------------------------------------------- core
def resolve_window(event: dict, today: dt.date, lookback_days: int) -> tuple[str, str]:
    """Explicit start/end (backfills) or a trailing window ending today.

    The trailing window re-reads recent days on purpose: EIA publishes with a
    1-2 day lag and may revise; the MERGE in the transform makes re-reads safe.
    """
    end = event.get("end") or today.isoformat()
    start = event.get("start") or (today - dt.timedelta(days=lookback_days)).isoformat()
    for name, value in (("start", start), ("end", end)):
        if not DATE_RE.match(str(value)):
            raise ExtractInputError(f"{name} must be YYYY-MM-DD, got {value!r}")
        try:
            dt.date.fromisoformat(value)
        except ValueError as e:  # 2024-02-31 passes the regex but isn't a date
            raise ExtractInputError(f"{name} {value!r}: {e}") from None
    if start > end:
        raise ExtractInputError(f"start {start} is after end {end}")
    return start, end


def run_extract(
    client: EiaClient,
    store: RawStore,
    run_id: str,
    route_name: str,
    start: str,
    end: str,
    page_size: int = MAX_PAGE_SIZE,
    log: Any = None,
) -> dict:
    if not RUN_ID_RE.match(run_id or ""):
        raise ExtractInputError(f"invalid run_id {run_id!r}")
    route = ROUTES.get(route_name)
    if route is None:
        raise ExtractInputError(f"unknown route {route_name!r}; expected one of {list(ROUTES)}")

    prefix = f"route={route.name}/run_id={run_id}/"
    keys: set[tuple] = set()
    rows_stored = 0
    api_total: int | None = None
    request_ids: list[str | None] = []
    pages = 0

    for pages, page in enumerate(client.iter_pages(route, start, end, page_size), start=1):
        if pages == 1:
            api_total = page.api_total
        outcome = store.put_immutable(f"{prefix}page={pages:05d}.json", page.raw)
        rows_stored += len(page.rows)
        keys.update(tuple(r.get(c) for c in route.natural_key) for r in page.rows)
        request_ids.append(page.request_id)
        if log:
            log.info("page stored", extra={"page": pages, "rows": len(page.rows), "write": outcome})

    check = reconcile(route, rows_stored, len(keys), api_total)
    manifest = {
        "run_id": run_id,
        "route": route.name,
        "start": start,
        "end": end,
        "pages": pages,
        "extracted_at": dt.datetime.now(dt.UTC).isoformat(timespec="seconds"),
        "eia_request_ids": request_ids,
        **check,
    }
    # Written even when reconciliation fails: the evidence stays in raw.
    store.put_metadata(f"{prefix}_manifest.json", json.dumps(manifest, indent=1).encode())
    if not check["reconciled"]:
        raise ReconciliationError(f"{route.name}: " + "; ".join(check["problems"]))

    return {
        "run_id": run_id,
        "route": route.name,
        "start": start,
        "end": end,
        "pages": pages,
        "rows_stored": rows_stored,
        "api_total": api_total,
        "raw_prefix": f"s3://{store.bucket}/{prefix}",
    }


# ----------------------------------------------------------------- handler
# Everything below only runs inside Lambda (Powertools comes from a layer).
_s3 = None


def handler(event: dict, context: Any) -> dict:
    global _s3
    import boto3
    from aws_lambda_powertools import Logger
    from aws_lambda_powertools.utilities import parameters

    logger = Logger(service="outage-extract")
    logger.append_keys(run_id=event.get("run_id"), route=event.get("route"))
    if context is not None:
        logger.set_correlation_id(getattr(context, "aws_request_id", None))

    start, end = resolve_window(
        event, dt.datetime.now(dt.UTC).date(), int(os.environ.get("LOOKBACK_DAYS", "7"))
    )
    # Cached for 5 min across warm invocations: one Secrets Manager call per
    # container, and a rotated key is picked up without a redeploy.
    api_key = parameters.get_secret(os.environ["EIA_SECRET_ARN"], max_age=300)
    if not api_key:
        raise RuntimeError("EIA secret is empty: run make put-secret")

    _s3 = _s3 or boto3.client("s3")
    result = run_extract(
        EiaClient(api_key=str(api_key)),
        RawStore(_s3, os.environ["RAW_BUCKET"]),
        event.get("run_id", ""),
        event.get("route", ""),
        start,
        end,
        log=logger,
    )
    # Each metric name x dimension set is a billed custom metric (US$0.30/month):
    # only what alarms and the dashboard use. Everything else is in the logs.
    emit({"RowsStored": result["rows_stored"]}, route=result["route"])
    logger.info("extract complete", extra=result)
    return result
