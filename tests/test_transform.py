import datetime as dt
import json

import pytest
from botocore.exceptions import ClientError

from conftest import FIXTURES
from outage_pipeline.transform import (
    Athena,
    AthenaQueryError,
    AthenaTransientError,
    Buckets,
    DataQualityError,
    RawNotReconciledError,
    TransformInputError,
    merge_sql,
    run_transform,
    type_and_dedupe,
    type_row,
    us09_merge_sql,
)

NOW = dt.datetime(2026, 11, 29, 12, 0, tzinfo=dt.UTC)


def fixture_rows(name):
    return json.loads((FIXTURES / f"{name}.json").read_text())["body"]["response"]["data"]


# ------------------------------------------------------------------ typing
def test_types_strings_into_numbers_and_renames_columns():
    row = type_row("generator", fixture_rows("generator_page1")[0])
    assert set(row) == {
        "period", "facility_id", "facility_name", "generator_id",
        "capacity_mw", "outage_mw", "percent_outage",
    }  # fmt: skip
    assert isinstance(row["capacity_mw"], float) and row["period"] == "2024-01-01"


@pytest.mark.parametrize(
    ("change", "reason"),
    [
        ({"period": ""}, "missing required key field 'period'"),
        ({"period": "2024-13-01"}, "month must be"),
        ({"facility": None}, "missing required key field 'facility'"),
        ({"capacity": None}, "missing required measure"),
        ({"outage": "n/a"}, "could not convert"),
        ({"outage": "-1"}, "negative"),
        ({"capacity": "100", "outage": "150"}, "outage exceeds capacity"),
        ({"capacity": "nan"}, "non-finite"),
    ],
)
def test_invalid_rows_are_rejected_with_a_reason(change, reason):
    src = {**fixture_rows("facility_page1")[0], **change}
    with pytest.raises(ValueError, match=reason):
        type_row("facility", src)


def test_optional_fields_may_be_missing():
    src = {**fixture_rows("facility_page1")[0], "facilityName": None, "percentOutage": None}
    src.update(capacity="200", outage="50")
    row = type_row("facility", src)
    assert row["facility_name"] is None
    assert row["percent_outage"] == 25.0  # derived when missing


def test_dedupe_keeps_one_row_per_natural_key_and_quarantines_bad_ones():
    rows = fixture_rows("us_page1")
    bad = {**rows[0], "period": "not-a-date"}
    typed = type_and_dedupe("us", [*rows, rows[0], bad])
    assert len(typed.rows) == 3
    assert typed.duplicates_dropped == 1
    assert len(typed.quarantined) == 1 and "row" in typed.quarantined[0]


# --------------------------------------------------------------------- SQL
def test_merge_is_keyed_on_the_natural_key_and_only_updates_changes():
    sql = merge_sql("generator", "op_acme_dev", "run-1")
    assert 'MERGE INTO "op_acme_dev"."generator_outages" t' in sql
    assert "ON t.period = s.period AND t.facility_id = s.facility_id " in sql
    assert "AND t.generator_id = s.generator_id" in sql
    assert "WHEN MATCHED AND (t.facility_name IS DISTINCT FROM s.facility_name" in sql
    assert "WHERE run_id = 'run-1'" in sql
    assert "WHEN NOT MATCHED THEN INSERT" in sql


def test_us09_is_outage_over_capacity_without_division_by_zero():
    sql = us09_merge_sql("op_acme_dev", "run-1")
    assert "outage_mw / NULLIF(capacity_mw, 0) AS offline_share" in sql


# --------------------------------------------------------------- end to end
class FakeS3:
    def __init__(self):
        self.objects = {}

    def put_object(self, Bucket, Key, Body, **_):
        self.objects[(Bucket, Key)] = Body

    def get_object(self, Bucket, Key):
        if (Bucket, Key) not in self.objects:
            raise ClientError({"Error": {"Code": "NoSuchKey"}}, "GetObject")
        body = self.objects[(Bucket, Key)]

        class B:
            def read(self):
                return body

        return {"Body": B()}


class FakeAthena:
    def __init__(self, fail_with=None):
        self.queries, self.fail_with = [], fail_with

    def start_query_execution(self, QueryString, WorkGroup, QueryExecutionContext):
        self.queries.append(QueryString)
        return {"QueryExecutionId": f"q{len(self.queries)}"}

    def get_query_execution(self, QueryExecutionId):
        if self.fail_with:
            return {
                "QueryExecution": {
                    "Status": {"State": "FAILED", "StateChangeReason": self.fail_with}
                }
            }
        return {"QueryExecution": {"Status": {"State": "SUCCEEDED"}}}


def seed_raw(s3, route, run_id, fixture, reconciled=True):
    rec = json.loads((FIXTURES / f"{fixture}.json").read_text())
    prefix = f"route={route}/run_id={run_id}/"
    s3.objects[("raw", prefix + "page=00001.json")] = json.dumps(rec["body"]).encode()
    manifest = {
        "pages": 1, "reconciled": reconciled,
        "rows_stored": len(rec["body"]["response"]["data"]),
        "api_total": int(rec["body"]["response"]["total"]),
    }  # fmt: skip
    s3.objects[("raw", prefix + "_manifest.json")] = json.dumps(manifest).encode()


def make(fail_with=None):
    s3, athena = FakeS3(), FakeAthena(fail_with)
    return (
        s3,
        athena,
        Buckets(s3, "raw", "curated"),
        Athena(athena, "wg", "op_acme_dev", sleep=lambda _: None),
    )


def test_full_run_stages_rows_and_merges_every_table():
    s3, athena, buckets, ath = make()
    seed_raw(s3, "us", "run-1", "us_page1")
    seed_raw(s3, "generator", "run-1", "generator_page1")

    result = run_transform(buckets, ath, "run-1", ["us", "generator"], now=NOW)

    assert result["routes"]["us"] == {
        "rows_stored": 3, "api_total": 5,
        "rows_in": 3, "rows_valid": 3, "rows_quarantined": 0, "duplicates_dropped": 0,
    }  # fmt: skip
    staged = s3.objects[("curated", "staging/us/run_id=run-1/rows.jsonl")].decode().splitlines()
    assert json.loads(staged[0])["ingested_at"] == "2026-11-29T12:00:00+00:00"
    tables = [q.split('"')[3] for q in athena.queries]
    assert tables == ["national_outages", "generator_outages", "fleet_offline_share"]


def test_refuses_raw_that_did_not_reconcile():
    s3, athena, buckets, ath = make()
    seed_raw(s3, "us", "run-1", "us_page1", reconciled=False)
    with pytest.raises(RawNotReconciledError):
        run_transform(buckets, ath, "run-1", ["us"], now=NOW)
    assert athena.queries == []


def test_missing_raw_is_a_clear_error():
    _, _, buckets, ath = make()
    with pytest.raises(RawNotReconciledError, match="no manifest"):
        run_transform(buckets, ath, "run-1", ["us"], now=NOW)


def test_too_many_invalid_rows_fail_before_touching_curated():
    s3, athena, buckets, ath = make()
    seed_raw(s3, "us", "run-1", "us_page1")
    page = json.loads(s3.objects[("raw", "route=us/run_id=run-1/page=00001.json")])
    page["response"]["data"][0]["capacity"] = "garbage"
    s3.objects[("raw", "route=us/run_id=run-1/page=00001.json")] = json.dumps(page).encode()

    with pytest.raises(DataQualityError, match="1/3 rows invalid"):
        run_transform(buckets, ath, "run-1", ["us"], now=NOW)
    assert athena.queries == []  # no MERGE ran
    assert ("curated", "quarantine/us/run_id=run-1/rows.jsonl") in s3.objects


def test_iceberg_commit_conflict_is_transient_other_failures_are_not():
    s3, _, buckets, ath = make("ICEBERG_COMMIT_ERROR: concurrent update")
    seed_raw(s3, "us", "run-1", "us_page1")
    with pytest.raises(AthenaTransientError):
        run_transform(buckets, ath, "run-1", ["us"], now=NOW)

    s3, _, buckets, ath = make("COLUMN_NOT_FOUND: line 1")
    seed_raw(s3, "us", "run-1", "us_page1")
    with pytest.raises(AthenaQueryError):
        run_transform(buckets, ath, "run-1", ["us"], now=NOW)


@pytest.mark.parametrize("run_id", ["x' OR '1'='1", "../a", ""])
def test_run_id_cannot_inject_sql_or_paths(run_id):
    _, _, buckets, ath = make()
    with pytest.raises(TransformInputError):
        run_transform(buckets, ath, run_id, ["us"], now=NOW)


def test_quality_counts_are_emitted_even_when_the_quality_gate_fails():
    s3, _, buckets, ath = make()
    seed_raw(s3, "us", "run-1", "us_page1")
    page = json.loads(s3.objects[("raw", "route=us/run_id=run-1/page=00001.json")])
    page["response"]["data"][0]["outage"] = "-5"
    s3.objects[("raw", "route=us/run_id=run-1/page=00001.json")] = json.dumps(page).encode()
    emitted = []
    with pytest.raises(DataQualityError):
        run_transform(
            buckets, ath, "run-1", ["us"], now=NOW, emit_counts=lambda r, c: emitted.append((r, c))
        )
    assert emitted == [("us", {
        "rows_stored": 3, "api_total": 5,
        "rows_in": 3, "rows_valid": 2, "rows_quarantined": 1, "duplicates_dropped": 0,
    })]  # fmt: skip
