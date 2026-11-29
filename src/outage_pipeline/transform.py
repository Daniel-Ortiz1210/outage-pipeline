"""Transform stage: raw pages of one run -> curated Iceberg tables.

Input:  {"run_id": "...", "routes": ["us", "facility", "generator"]}
        (routes may also be the extract results: [{"route": "us", ...}, ...])
Output: {"run_id", "routes": {route: counts}}

Per route: refuse unreconciled raw -> type + validate (invalid rows to
quarantine) -> dedupe on the natural key -> staging JSON lines -> Athena MERGE
into the curated Iceberg table. Then the US09 table is merged from national.
Never calls the EIA API: a failed transform is retried from raw.
"""

from __future__ import annotations

import datetime as dt
import json
import math
import os
import time
from dataclasses import dataclass, field
from typing import Any

from botocore.exceptions import ClientError

from .common.metrics import emit
from .common.routes import ROUTES, Route
from .extract import RUN_ID_RE

# ------------------------------------------------------------------ schema
# Curated column -> source field, per route. Keys first.
COLUMNS: dict[str, list[tuple[str, str]]] = {
    "us": [("period", "period")],
    "facility": [
        ("period", "period"),
        ("facility_id", "facility"),
        ("facility_name", "facilityName"),
    ],
    "generator": [
        ("period", "period"),
        ("facility_id", "facility"),
        ("facility_name", "facilityName"),
        ("generator_id", "generator"),
    ],
}
KEY_COLUMNS = {
    "us": ["period"],
    "facility": ["period", "facility_id"],
    "generator": ["period", "facility_id", "generator_id"],
}
MEASURE_COLUMNS = [
    ("capacity_mw", "capacity"),
    ("outage_mw", "outage"),
    ("percent_outage", "percentOutage"),
]
TABLES = {
    "us": "national_outages",
    "facility": "facility_outages",
    "generator": "generator_outages",
}
US09_TABLE = "fleet_offline_share"


class TransformInputError(ValueError):
    """Bad event. Not retryable."""


class RawNotReconciledError(Exception):
    """The run's extract did not reconcile (or never finished). Not retryable."""


class DataQualityError(Exception):
    """Too many invalid rows: curated is left untouched. Not retryable."""


class AthenaQueryError(Exception):
    """A query failed. Not retryable unless it's an Iceberg commit conflict."""


class AthenaTransientError(Exception):
    """Iceberg commit conflict or throttling: safe to retry the whole transform."""


# ------------------------------------------------------- typing/validation
@dataclass
class Typed:
    rows: list[dict] = field(default_factory=list)
    quarantined: list[dict] = field(default_factory=list)
    duplicates_dropped: int = 0


def _number(value: Any) -> float | None:
    if value is None or value == "":
        return None
    n = float(value)  # ValueError on garbage -> row is quarantined
    if not math.isfinite(n):
        raise ValueError(f"non-finite number {value!r}")
    return n


def type_row(route: str, src: dict) -> dict:
    """One raw row -> typed curated row. Raises ValueError with the reason.

    Required: the natural key (no key, no idempotent MERGE) and capacity/outage
    (they are US09's numerator and denominator). percentOutage is derivable,
    facilityName is descriptive: both optional.
    """
    out: dict[str, Any] = {}
    for col, src_name in COLUMNS[route]:
        value = src.get(src_name)
        value = value.strip() if isinstance(value, str) else value
        if col in KEY_COLUMNS[route] and not value:
            raise ValueError(f"missing required key field {src_name!r}")
        out[col] = value or None
    dt.date.fromisoformat(out["period"])  # rejects malformed dates

    for col, src_name in MEASURE_COLUMNS:
        out[col] = _number(src.get(src_name))
    if out["capacity_mw"] is None or out["outage_mw"] is None:
        raise ValueError("missing required measure capacity/outage")
    if out["capacity_mw"] < 0 or out["outage_mw"] < 0:
        raise ValueError("negative capacity/outage")
    if out["outage_mw"] > out["capacity_mw"] * 1.001:  # tolerate rounding
        raise ValueError("outage exceeds capacity")
    if out["percent_outage"] is None and out["capacity_mw"] > 0:
        out["percent_outage"] = round(100 * out["outage_mw"] / out["capacity_mw"], 2)
    return out


def type_and_dedupe(route: str, raw_rows: list[dict]) -> Typed:
    result = Typed()
    by_key: dict[tuple, dict] = {}
    for src in raw_rows:
        try:
            row = type_row(route, src)
        except (ValueError, TypeError) as e:
            result.quarantined.append({"reason": str(e), "row": src})
            continue
        key = tuple(row[c] for c in KEY_COLUMNS[route])
        if key in by_key:
            result.duplicates_dropped += 1
        by_key[key] = row  # last occurrence wins
    result.rows = list(by_key.values())
    return result


# ---------------------------------------------------------------------- SQL
def merge_sql(route: str, database: str, run_id: str) -> str:
    """MERGE staging(run_id) into the curated table on the natural key.

    run_id is validated against RUN_ID_RE (no quotes possible) before it gets
    here. Rows are updated only when a value changed, so a replay is a no-op.
    """
    _check_run_id(run_id)
    keys = KEY_COLUMNS[route]
    attrs = [c for c, _ in COLUMNS[route] if c not in keys] + [c for c, _ in MEASURE_COLUMNS]
    cols = keys + attrs
    select = ", ".join(
        ["CAST(period AS date) AS period"]
        + [c for c in cols if c != "period"]
        + [
            "run_id AS _run_id",
            "CAST(from_iso8601_timestamp(ingested_at) AS timestamp(6)) AS _ingested_at",
        ]
    )
    on = " AND ".join(f"t.{k} = s.{k}" for k in keys)
    changed = " OR ".join(f"t.{c} IS DISTINCT FROM s.{c}" for c in attrs)
    update = ", ".join(f"{c} = s.{c}" for c in [*attrs, "_run_id", "_ingested_at"])
    all_cols = [*cols, "_run_id", "_ingested_at"]
    return (
        f'MERGE INTO "{database}"."{TABLES[route]}" t\n'
        f'USING (SELECT {select} FROM "{database}"."staging_{route}" '
        f"WHERE run_id = '{run_id}') s\n"
        f"ON {on}\n"
        f"WHEN MATCHED AND ({changed}) THEN UPDATE SET {update}\n"
        f"WHEN NOT MATCHED THEN INSERT ({', '.join(all_cols)}) "
        f"VALUES ({', '.join('s.' + c for c in all_cols)})"
    )


def us09_merge_sql(database: str, run_id: str) -> str:
    """US09: share of total fleet capacity offline per day, from the national grain."""
    _check_run_id(run_id)
    return (
        f'MERGE INTO "{database}"."{US09_TABLE}" t\n'
        f"USING (SELECT CAST(period AS date) AS period, capacity_mw, outage_mw, "
        f"outage_mw / NULLIF(capacity_mw, 0) AS offline_share, run_id AS _run_id, "
        f"CAST(from_iso8601_timestamp(ingested_at) AS timestamp(6)) AS _ingested_at "
        f'FROM "{database}"."staging_us" WHERE run_id = \'{run_id}\') s\n'
        f"ON t.period = s.period\n"
        f"WHEN MATCHED AND (t.capacity_mw IS DISTINCT FROM s.capacity_mw "
        f"OR t.outage_mw IS DISTINCT FROM s.outage_mw) THEN UPDATE SET "
        f"capacity_mw = s.capacity_mw, outage_mw = s.outage_mw, offline_share = s.offline_share, "
        f"_run_id = s._run_id, _ingested_at = s._ingested_at\n"
        f"WHEN NOT MATCHED THEN INSERT (period, capacity_mw, outage_mw, offline_share, "
        f"_run_id, _ingested_at) VALUES (s.period, s.capacity_mw, s.outage_mw, s.offline_share, "
        f"s._run_id, s._ingested_at)"
    )


def _check_run_id(run_id: str) -> None:
    # Defense in depth: the only value interpolated into SQL. Athena DML has no
    # bind parameters for this, so the allow-list regex (no quotes) is the guard.
    if not RUN_ID_RE.match(run_id or ""):
        raise TransformInputError(f"invalid run_id {run_id!r}")


# --------------------------------------------------------------- AWS ports
@dataclass
class Athena:
    client: Any
    workgroup: str
    database: str
    poll_s: float = 1.0
    sleep: Any = time.sleep

    def run(self, sql: str) -> str:
        qid = self.client.start_query_execution(
            QueryString=sql,
            WorkGroup=self.workgroup,
            QueryExecutionContext={"Database": self.database},
        )["QueryExecutionId"]
        while True:
            status = self.client.get_query_execution(QueryExecutionId=qid)["QueryExecution"][
                "Status"
            ]
            state = status["State"]
            if state == "SUCCEEDED":
                return qid
            if state in ("FAILED", "CANCELLED"):
                reason = status.get("StateChangeReason", state)
                if "ICEBERG_COMMIT_ERROR" in reason or "TooManyRequests" in reason:
                    raise AthenaTransientError(f"{qid}: {reason}")
                raise AthenaQueryError(f"{qid}: {reason}")
            self.sleep(self.poll_s)


@dataclass
class Buckets:
    s3: Any
    raw: str
    curated: str

    def raw_pages(self, route: str, run_id: str) -> tuple[dict, list[dict]]:
        prefix = f"route={route}/run_id={run_id}/"
        try:
            manifest = json.loads(self._get(self.raw, prefix + "_manifest.json"))
        except ClientError as e:
            if e.response.get("Error", {}).get("Code") not in ("NoSuchKey", "404"):
                raise
            raise RawNotReconciledError(f"no manifest for {route} run {run_id}") from None
        rows: list[dict] = []
        for n in range(1, int(manifest["pages"]) + 1):
            body = json.loads(self._get(self.raw, f"{prefix}page={n:05d}.json"))
            rows.extend(body["response"]["data"])
        return manifest, rows

    def put_lines(self, key: str, records: list[dict]) -> None:
        body = "\n".join(json.dumps(r, separators=(",", ":")) for r in records).encode()
        self.s3.put_object(
            Bucket=self.curated, Key=key, Body=body, ContentType="application/x-ndjson"
        )

    def _get(self, bucket: str, key: str) -> bytes:
        return self.s3.get_object(Bucket=bucket, Key=key)["Body"].read()


# -------------------------------------------------------------------- core
def run_transform(
    buckets: Buckets,
    athena: Athena,
    run_id: str,
    routes: list[str],
    max_quarantine_ratio: float = 0.05,
    now: dt.datetime | None = None,
    log: Any = None,
    emit_counts: Any = None,
) -> dict:
    if not RUN_ID_RE.match(run_id or ""):
        raise TransformInputError(f"invalid run_id {run_id!r}")
    unknown = [r for r in routes if r not in ROUTES]
    if unknown or not routes:
        raise TransformInputError(f"unknown or empty routes {routes!r}")
    ingested_at = (now or dt.datetime.now(dt.UTC)).isoformat(timespec="seconds")

    # 1) Validate every route before touching curated: all-or-nothing on quality.
    prepared: dict[str, Typed] = {}
    counts: dict[str, dict] = {}
    for name in routes:
        route: Route = ROUTES[name]
        manifest, raw_rows = buckets.raw_pages(name, run_id)
        if not manifest.get("reconciled"):
            raise RawNotReconciledError(f"{name} run {run_id} did not reconcile: refusing")
        typed = type_and_dedupe(route.name, raw_rows)
        if typed.quarantined:
            buckets.put_lines(f"quarantine/{name}/run_id={run_id}/rows.jsonl", typed.quarantined)
        ratio = len(typed.quarantined) / len(raw_rows) if raw_rows else 0.0
        counts[name] = {
            # From the extract's manifest: lets a resumed run (resume_from=transform)
            # still report what was extracted, without having run the extract.
            "rows_stored": manifest.get("rows_stored"),
            "api_total": manifest.get("api_total"),
            "rows_in": len(raw_rows),
            "rows_valid": len(typed.rows),
            "rows_quarantined": len(typed.quarantined),
            "duplicates_dropped": typed.duplicates_dropped,
        }
        if log:
            log.info("route typed", extra={"route": name, **counts[name]})
        if emit_counts:  # before the quality gate, so a failing run still reports it
            emit_counts(name, counts[name])
        if ratio > max_quarantine_ratio:
            raise DataQualityError(
                f"{name}: {len(typed.quarantined)}/{len(raw_rows)} rows invalid "
                f"({ratio:.1%} > {max_quarantine_ratio:.0%}); curated untouched"
            )
        prepared[name] = typed

    # 2) Stage and merge. Staging is keyed by run_id, so a retry overwrites its
    #    own staging and the MERGE stays idempotent.
    for name, typed in prepared.items():
        records = [{**r, "ingested_at": ingested_at} for r in typed.rows]
        buckets.put_lines(f"staging/{name}/run_id={run_id}/rows.jsonl", records)
        if records:
            athena.run(merge_sql(name, athena.database, run_id))
    if "us" in prepared and prepared["us"].rows:
        athena.run(us09_merge_sql(athena.database, run_id))

    return {"run_id": run_id, "routes": counts}


# ----------------------------------------------------------------- handler
_clients: dict[str, Any] = {}


def handler(event: dict, context: Any) -> dict:
    import boto3
    from aws_lambda_powertools import Logger

    logger = Logger(service="outage-transform")
    logger.append_keys(run_id=event.get("run_id"))
    routes = [r["route"] if isinstance(r, dict) else r for r in event.get("routes", [])]
    for svc in ("s3", "athena"):
        _clients.setdefault(svc, boto3.client(svc))

    result = run_transform(
        Buckets(_clients["s3"], os.environ["RAW_BUCKET"], os.environ["CURATED_BUCKET"]),
        Athena(_clients["athena"], os.environ["ATHENA_WORKGROUP"], os.environ["GLUE_DATABASE"]),
        event.get("run_id", ""),
        routes,
        max_quarantine_ratio=float(os.environ.get("MAX_QUARANTINE_RATIO", "0.05")),
        log=logger,
        emit_counts=lambda route, c: emit(
            {"RowsValid": c["rows_valid"], "RowsQuarantined": c["rows_quarantined"]}, route=route
        ),
    )
    logger.info("transform complete", extra=result)
    return result
