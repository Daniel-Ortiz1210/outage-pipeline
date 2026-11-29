from urllib.parse import parse_qs, urlparse

import pytest

from conftest import TIMEOUT, empty_page, fixture_response, json_response
from outage_pipeline.common.eia import (
    EiaAuthError,
    EiaRequestError,
    EiaThrottled,
    EiaUpstreamError,
)
from outage_pipeline.common.routes import ROUTES

US, FACILITY = ROUTES["us"], ROUTES["facility"]


def query(url):
    return parse_qs(urlparse(url).query)


# ----------------------------------------------------------------- pagination
def test_paginates_until_a_short_page(make_client):
    # Recorded with length=3: page 1 has 3 rows, page 2 the remaining 2 (total "5").
    client, t = make_client(fixture_response("us_page1"), fixture_response("us_page2"))
    pages = list(client.iter_pages(US, "2024-01-01", "2024-01-05", page_size=3))

    assert [len(p.rows) for p in pages] == [3, 2]
    assert [query(u)["offset"] for u, _ in t.calls] == [["0"], ["3"]]
    assert pages[0].api_total == 5  # parsed from the string "5"


def test_does_not_trust_total_to_stop(make_client):
    # facility claims total=93 but has fewer rows: an empty page must end the loop
    # instead of requesting offsets up to 93.
    client, t = make_client(fixture_response("facility_page1"), empty_page(93))
    pages = list(client.iter_pages(FACILITY, "2024-01-01", "2024-01-01", page_size=5))

    assert [len(p.rows) for p in pages] == [5, 0]
    assert len(t.calls) == 2


def test_requests_a_stable_sort_on_the_natural_key(make_client):
    client, t = make_client(fixture_response("facility_page1"))
    client.fetch_page(FACILITY, "2024-01-01", "2024-01-01", 0, 5000)
    q = query(t.calls[0][0])
    assert q["sort[0][column]"] == ["period"] and q["sort[1][column]"] == ["facility"]
    assert q["data[0]"] == ["capacity"]


def test_api_key_goes_in_a_header_never_in_the_url(make_client):
    client, t = make_client(fixture_response("us_page2"))
    client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 5000)
    url, headers = t.calls[0]
    assert headers["X-Api-Key"] == "test-key"
    assert "test-key" not in url and "api_key" not in url
    assert "test-key" not in repr(client)


def test_rejects_page_size_above_the_api_limit(make_client):
    client, _ = make_client()
    with pytest.raises(ValueError):
        next(client.iter_pages(US, "2024-01-01", "2024-01-05", page_size=5001))


# --------------------------------------------------------------------- errors
def test_invalid_key_fails_fast_without_retrying(make_client, sleeps):
    client, t = make_client(fixture_response("error_invalid_key"))
    with pytest.raises(EiaAuthError):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert len(t.calls) == 1 and sleeps == []


def test_key_error_in_a_200_body_is_an_auth_error(make_client):
    client, _ = make_client(json_response({"error": {"code": "API_KEY_MISSING"}}))
    with pytest.raises(EiaAuthError):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)


def test_other_4xx_is_not_retried(make_client, sleeps):
    client, t = make_client(json_response({"error": "bad facet"}, status=400))
    with pytest.raises(EiaRequestError):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert len(t.calls) == 1


def test_html_504_is_retried_then_succeeds(make_client, sleeps):
    client, t = make_client(fixture_response("error_upstream_504"), fixture_response("us_page2"))
    page = client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert len(page.rows) == 2 and len(t.calls) == 2 and len(sleeps) == 1


def test_persistent_504_raises_upstream_error_after_max_attempts(make_client, sleeps):
    client, t = make_client(*[fixture_response("error_upstream_504")] * 3)
    with pytest.raises(EiaUpstreamError, match="HTTP 504 after 3 attempts"):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert len(t.calls) == 3
    assert len(sleeps) == 2 and 2 <= sleeps[0] < 4 <= sleeps[1] < 6  # exponential + jitter


def test_timeout_is_retried(make_client):
    client, t = make_client(TIMEOUT, fixture_response("us_page2"))
    assert len(client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10).rows) == 2


def test_persistent_timeout_raises_upstream_error(make_client):
    client, _ = make_client(TIMEOUT, TIMEOUT, TIMEOUT)
    with pytest.raises(EiaUpstreamError, match="network error"):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)


def test_html_body_on_200_is_not_parsed_as_data(make_client):
    from outage_pipeline.common.eia import HttpResponse

    html = HttpResponse(200, {}, b"<html>maintenance</html>")
    client, _ = make_client(html, html, html)
    with pytest.raises(EiaUpstreamError, match="non-JSON"):
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)


def test_long_retry_after_fails_fast_without_sleeping(make_client, sleeps):
    client, t = make_client(json_response({}, status=429, headers={"Retry-After": "61814"}))
    with pytest.raises(EiaThrottled) as exc:
        client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert exc.value.retry_after == 61814
    assert sleeps == [] and len(t.calls) == 1


def test_short_retry_after_is_honoured(make_client, sleeps):
    client, _ = make_client(
        json_response({}, status=429, headers={"retry-after": "5"}), fixture_response("us_page2")
    )
    client.fetch_page(US, "2024-01-01", "2024-01-05", 0, 10)
    assert sleeps == [5]
