"""Minimal EIA API v2 client: pagination, retries and typed errors.

Behaviour is driven by what the API actually does (docs/eia-api.md):
  * every value is a string, including response.total
  * response.total is wrong on the facility route, so pagination stops on a
    short or empty page, never on offset >= total
  * 429 carries Retry-After (observed ~17 h): wait only if it is short,
    otherwise fail fast and let the orchestrator decide
  * 5xx can be an HTML page from the CDN after ~60 s: never assume JSON
The API key travels in the X-Api-Key header, never in the URL, so it can't
leak through logged URLs or exception messages.
"""

from __future__ import annotations

import json
import random
import time
import urllib.error
import urllib.parse
import urllib.request
from collections.abc import Callable, Iterator
from dataclasses import dataclass, field

from .routes import MEASURES, Route

BASE_URL = "https://api.eia.gov/v2/"
MAX_PAGE_SIZE = 5000  # hard limit of the API for JSON responses


# ------------------------------------------------------------------ errors
# Class names become the Lambda errorType, which Step Functions matches in
# Retry/Catch: retry EiaUpstreamError/EiaThrottled, never EiaAuthError.
class EiaError(Exception):
    """Base class for every EIA client error."""


class EiaAuthError(EiaError):
    """Missing/invalid API key (403, or an API_KEY_* error body). Not retryable."""


class EiaRequestError(EiaError):
    """The API rejected the request itself (other 4xx). Not retryable."""


class EiaThrottled(EiaError):
    """429 with a Retry-After too long to wait inside one invocation."""

    def __init__(self, retry_after: int | None):
        super().__init__(f"EIA rate limit hit; Retry-After={retry_after}s")
        self.retry_after = retry_after


class EiaUpstreamError(EiaError):
    """5xx, timeout, network error or non-JSON body, after all retries."""


# --------------------------------------------------------------- transport
@dataclass
class HttpResponse:
    status: int
    headers: dict[str, str]
    body: bytes


class TransportError(Exception):
    """Network-level failure (timeout, DNS, connection reset)."""


Transport = Callable[[str, dict[str, str], float], HttpResponse]


def urllib_transport(url: str, headers: dict[str, str], timeout: float) -> HttpResponse:
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return HttpResponse(resp.status, dict(resp.headers), resp.read())
    except urllib.error.HTTPError as e:  # non-2xx still has status/body
        return HttpResponse(e.code, dict(e.headers or {}), e.read() or b"")
    except (urllib.error.URLError, TimeoutError, ConnectionError) as e:
        raise TransportError(type(e).__name__) from e


# ------------------------------------------------------------------ client
@dataclass
class Page:
    rows: list[dict]
    api_total: int | None  # what the API claims; not trusted for facility
    raw: bytes  # body exactly as received, stored untouched in the raw zone
    request_id: str | None  # x-api-umbrella-request-id, for EIA support


@dataclass
class EiaClient:
    api_key: str = field(repr=False)  # never printed in reprs or logs
    transport: Transport = urllib_transport
    timeout_s: float = 70.0  # the CDN gives up at ~60 s; don't cut it shorter
    max_attempts: int = 3
    backoff_base_s: float = 2.0
    max_retry_wait_s: int = 30  # longer Retry-After -> EiaThrottled
    sleep: Callable[[float], None] = time.sleep
    base_url: str = BASE_URL

    def iter_pages(
        self, route: Route, start: str, end: str, page_size: int = MAX_PAGE_SIZE
    ) -> Iterator[Page]:
        """Yield every page for [start, end]. Stops on a short or empty page."""
        if not 0 < page_size <= MAX_PAGE_SIZE:
            raise ValueError(f"page_size must be 1..{MAX_PAGE_SIZE}")
        offset = 0
        # Upper bound so an API bug can't make us loop until the Lambda timeout.
        for _ in range(10_000):
            page = self.fetch_page(route, start, end, offset, page_size)
            yield page
            if len(page.rows) < page_size:
                return
            offset += len(page.rows)
        raise EiaUpstreamError("pagination did not terminate after 10000 pages")

    def fetch_page(self, route: Route, start: str, end: str, offset: int, length: int) -> Page:
        params: list[tuple[str, str | int]] = [("frequency", "daily")]
        params += [(f"data[{i}]", m) for i, m in enumerate(MEASURES)]
        params += [("start", start), ("end", end)]
        # Stable sort on the full natural key: without it rows can shift
        # between pages and we'd get duplicates or gaps.
        for i, col in enumerate(route.natural_key):
            params += [(f"sort[{i}][column]", col), (f"sort[{i}][direction]", "asc")]
        params += [("offset", offset), ("length", length)]
        url = f"{self.base_url}{route.path}/data/?{urllib.parse.urlencode(params)}"
        return self._get(url)

    # -------------------------------------------------------------- internals
    def _get(self, url: str) -> Page:
        headers = {"X-Api-Key": self.api_key, "Accept": "application/json"}
        for attempt in range(1, self.max_attempts + 1):
            last = attempt == self.max_attempts
            try:
                resp = self.transport(url, headers, self.timeout_s)
            except TransportError as e:
                if last:
                    raise EiaUpstreamError(f"network error after {attempt} attempts: {e}") from e
                self._backoff(attempt)
                continue

            request_id = _header(resp.headers, "x-api-umbrella-request-id")

            if resp.status == 429:
                retry_after = _parse_retry_after(resp.headers)
                if retry_after is not None and retry_after <= self.max_retry_wait_s and not last:
                    self.sleep(retry_after)
                    continue
                raise EiaThrottled(retry_after)

            if resp.status in (401, 403):
                raise EiaAuthError(f"EIA rejected the API key (HTTP {resp.status}, {request_id=})")

            if resp.status >= 500:
                if last:
                    raise EiaUpstreamError(
                        f"HTTP {resp.status} after {attempt} attempts ({request_id=})"
                    )
                self._backoff(attempt)
                continue

            if resp.status != 200:
                raise EiaRequestError(f"HTTP {resp.status} ({request_id=})")

            try:
                body = json.loads(resp.body)
            except ValueError:
                # A 200 with an HTML body is an upstream fault, worth retrying.
                if last:
                    raise EiaUpstreamError(f"non-JSON body on HTTP 200 ({request_id=})") from None
                self._backoff(attempt)
                continue

            return _to_page(body, resp.body, request_id)

        raise AssertionError("unreachable")  # pragma: no cover

    def _backoff(self, attempt: int) -> None:
        # Exponential with full jitter: 2 s, 4 s, ... plus up to one base unit.
        delay = self.backoff_base_s * 2 ** (attempt - 1)
        self.sleep(delay + random.uniform(0, self.backoff_base_s))  # noqa: S311


def _to_page(body: dict, raw: bytes, request_id: str | None) -> Page:
    if "error" in body:  # some errors come back as HTTP 200 with an error body
        code = str(body["error"].get("code", "")) if isinstance(body["error"], dict) else ""
        if code.startswith("API_KEY"):
            raise EiaAuthError(f"EIA API key error {code} ({request_id=})")
        raise EiaRequestError(f"EIA error {code or body['error']!r} ({request_id=})")
    response = body.get("response")
    if not isinstance(response, dict) or not isinstance(response.get("data"), list):
        raise EiaUpstreamError(f"unexpected response shape ({request_id=})")
    total = response.get("total")
    return Page(
        rows=response["data"],
        api_total=int(total) if total is not None else None,  # it's a string
        raw=raw,
        request_id=request_id,
    )


def _header(headers: dict[str, str], name: str) -> str | None:
    return next((v for k, v in headers.items() if k.lower() == name), None)


def _parse_retry_after(headers: dict[str, str]) -> int | None:
    value = _header(headers, "retry-after")
    try:
        return int(value) if value is not None else None
    except ValueError:  # HTTP-date form: treat as "too long to wait"
        return None
