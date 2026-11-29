import datetime as dt
import json

import pytest

from conftest import FakeS3, empty_page, fixture_response, json_response
from outage_pipeline.common.routes import ROUTES
from outage_pipeline.extract import (
    ExtractInputError,
    RawConflictError,
    RawStore,
    ReconciliationError,
    reconcile,
    resolve_window,
    run_extract,
)

BUCKET = "op-acme-dev-raw-123"


@pytest.fixture
def s3():
    return FakeS3()


def extract(client, s3, route="us", run_id="run-1", page_size=3):
    return run_extract(
        client, RawStore(s3, BUCKET), run_id, route, "2024-01-01", "2024-01-05", page_size
    )


def manifest(s3, route="us", run_id="run-1"):
    return json.loads(s3.objects[f"route={route}/run_id={run_id}/_manifest.json"])


# ------------------------------------------------------------------ happy path
def test_stores_every_page_untouched_and_reconciles(make_client, s3):
    p1, p2 = fixture_response("us_page1"), fixture_response("us_page2")
    client, _ = make_client(p1, p2)

    result = extract(client, s3)

    assert result["rows_stored"] == 5 and result["api_total"] == 5 and result["pages"] == 2
    assert s3.objects["route=us/run_id=run-1/page=00001.json"] == p1.body  # byte-for-byte
    assert s3.objects["route=us/run_id=run-1/page=00002.json"] == p2.body
    assert manifest(s3)["reconciled"] is True


def test_facility_reconciles_despite_its_inflated_total(make_client, s3):
    client, _ = make_client(fixture_response("facility_page1"), empty_page(93))
    result = extract(client, s3, route="facility", page_size=5)
    assert result["rows_stored"] == 5 and result["api_total"] == 93
    assert manifest(s3, "facility")["rule"] == "rows <= api_total"


# -------------------------------------------------------------- reconciliation
def test_reliable_route_with_missing_rows_fails_and_keeps_evidence(make_client, s3):
    # generator's total (93) is reliable: storing only 5 rows means data is missing.
    client, _ = make_client(fixture_response("generator_page1"), empty_page(93))
    with pytest.raises(ReconciliationError, match="stored 5 rows but API reported 93"):
        extract(client, s3, route="generator", page_size=5)
    m = manifest(s3, "generator")
    assert m["reconciled"] is False and m["rows_stored"] == 5 and m["api_total"] == 93


def test_duplicate_rows_across_pages_fail_reconciliation(make_client, s3):
    row = {"period": "2024-01-01", "capacity": "1", "outage": "0", "percentOutage": "0"}
    page = json_response({"response": {"total": "2", "data": [row, row]}})
    client, _ = make_client(page)
    with pytest.raises(ReconciliationError, match="1 duplicate natural keys"):
        extract(client, s3)


@pytest.mark.parametrize(
    ("route", "rows", "keys", "total", "ok"),
    [
        ("us", 5, 5, 5, True),
        ("us", 4, 4, 5, False),
        ("us", 5, 5, None, False),
        ("facility", 54, 54, 93, True),  # the real 2024-01-01 numbers
        ("facility", 94, 94, 93, False),
        ("generator", 93, 93, 93, True),
    ],
)
def test_reconcile_rules(route, rows, keys, total, ok):
    assert reconcile(ROUTES[route], rows, keys, total)["reconciled"] is ok


# ----------------------------------------------------------- raw immutability
def test_retried_run_with_identical_data_is_idempotent(make_client, s3):
    client, _ = make_client(fixture_response("us_page1"), fixture_response("us_page2"))
    extract(client, s3)
    client, _ = make_client(fixture_response("us_page1"), fixture_response("us_page2"))
    assert extract(client, s3)["rows_stored"] == 5  # same bytes: no error


def test_raw_is_never_overwritten_with_different_content(make_client, s3):
    client, _ = make_client(fixture_response("us_page1"), fixture_response("us_page2"))
    extract(client, s3)
    client, _ = make_client(fixture_response("us_page2"))  # different bytes, same key
    with pytest.raises(RawConflictError):
        extract(client, s3)
    assert s3.objects["route=us/run_id=run-1/page=00001.json"] == fixture_response("us_page1").body


# ---------------------------------------------------------------------- input
@pytest.mark.parametrize("run_id", ["", "../other-tenant", "a/b", "x" * 81])
def test_rejects_run_ids_that_could_escape_the_prefix(make_client, s3, run_id):
    client, _ = make_client()
    with pytest.raises(ExtractInputError):
        extract(client, s3, run_id=run_id)


def test_rejects_unknown_route(make_client, s3):
    client, _ = make_client()
    with pytest.raises(ExtractInputError, match="unknown route"):
        extract(client, s3, route="plants")


def test_window_defaults_to_trailing_lookback():
    assert resolve_window({}, dt.date(2026, 11, 28), 7) == ("2026-11-21", "2026-11-28")


def test_window_accepts_explicit_backfill():
    event = {"start": "2007-01-01", "end": "2007-12-31"}
    assert resolve_window(event, dt.date(2026, 11, 28), 7) == ("2007-01-01", "2007-12-31")


@pytest.mark.parametrize(
    "event",
    [{"start": "2024-02-31"}, {"start": "yesterday"}, {"start": "2024-02-01", "end": "2024-01-01"}],
)
def test_window_rejects_bad_dates(event):
    # Exactly ExtractInputError: its name is what Step Functions and the
    # Operator see (a bare ValueError slipped through here once).
    with pytest.raises(ExtractInputError):
        resolve_window(event, dt.date(2026, 11, 28), 7)
