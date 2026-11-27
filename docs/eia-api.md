# EIA API v2 — Nuclear Outages: what we observed

Discovered from the metadata endpoints on 2026-11-27 (API version 2.1.14).

## Routes
| Route | Grain | Facets (dimensions) | Natural key (candidate) |
|---|---|---|---|
| `us-nuclear-outages` | national, daily | — | `period` |
| `facility-nuclear-outages` | plant, daily | `facility` | `period, facility` |
| `generator-nuclear-outages` | unit, daily | `facility`, `generator` | `period, facility, generator` |

- Frequency: `daily` only. Period format `YYYY-MM-DD`.
- History: `2007-01-01` → yesterday (`endPeriod` was `2026-11-25` on 2026-11-27, so data lags ~1-2 days).
- Measures on every route: `capacity` (MW), `outage` (MW), `percentOutage` (%).
- Measures must be requested explicitly (`data[]=capacity&data[]=outage&data[]=percentOutage`), otherwise only dimensions come back.

## Pagination
- `offset` + `length`; max `length` is 5000 rows per request.
- `response.total` reports the full row count for the query → used for reconciliation
  (rows stored vs. API total). _To confirm: type (string vs int) once we have a key._
- A stable `sort` (by `period` then facets) is required so pages don't shift between requests.

## Errors and rate limiting (observed)
| Situation | Response | Our handling |
|---|---|---|
| No key | `200`-style JSON body `{"error":{"code":"API_KEY_MISSING"}}` | Non-retryable config error → fail run, alert |
| Rate limited | **HTTP 429** with `Retry-After` header (seconds; observed `61814` ≈ 17 h on `DEMO_KEY`) | Retry with backoff only if `Retry-After` is short; otherwise fail fast as `Throttled` (don't burn Lambda time sleeping) |
| Invalid key | **HTTP 403**, JSON `{"error":{"code":"API_KEY_INVALID"}}` (returned fast) | Non-retryable → fail run, alert ("bad credentials" outcome) |
| Backend down | **HTTP 504 after ~60 s**, **HTML** body from the Akamai CDN (`errors.edgesuite.net`), not JSON. Metadata endpoints still answered 200 at the same time | Retryable with backoff; client must not assume a JSON body; Lambda timeout must cover attempts × 60 s |

Two layers sit in front of EIA: Akamai (CDN, produces the HTML 504s) and API Umbrella
(`x-api-umbrella-request-id` header, produces 403/429 JSON). Log the request id for support tickets.

Observed on 2026-11-27: data endpoints returned 504 for every call over several
minutes while `/v2/nuclear-outages/` metadata returned 200 — a health check against
metadata alone would report the API as healthy when it isn't.

**Lesson:** `DEMO_KEY` is shared and exhausted almost immediately; never use it in the pipeline.
