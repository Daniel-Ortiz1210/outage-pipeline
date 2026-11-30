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
  (rows stored vs. API total). It arrives as a **string** (`"93"`), and it is wrong on the
  facility route (see below), so reconciliation is route-aware.
- A stable `sort` (by `period` then facets) is required so pages don't shift between requests.

## Data shape (from recorded fixtures)
- **Every value is a string**, including measures (`"capacity": "3755.8"`) and
  `response.total` (`"93"`). Typing happens in the transform; reconciliation must `int()` the total.
- Extra columns: `facilityName` (facility, generator), and `*-units` per measure
  (constant: megawatts / percent → dropped in curated, documented in the catalog instead).
- `facility` and `generator` are string codes (`"46"`, `"1"`); keep them as strings
  (generator ids are not guaranteed numeric).

## ⚠️ `response.total` is wrong on the facility route
Full download of 2024-01-01 (`length=5000`, single page):

| Route | `total` reported | Rows returned | Distinct natural keys | Σ capacity (MW) |
|---|---|---|---|---|
| national | — | 1 | 1 | 98,015.8 |
| facility | **93** | **54** | 54 | 98,015.8 |
| generator | 93 | 93 | 93 | 98,015.8 |

The facility route reports the **generator** row count as its total. The rows themselves
are complete: no duplicates, and capacity adds up to the national figure.

Consequences for the pipeline:
1. **Pagination must stop on an empty or short page**, not on `offset >= total`
   (with small pages, offsets 54–92 would return empty pages forever-ish).
2. **Reconciliation is route-aware.** We always *record* `api_total` and `rows_stored`
   (as the brief asks). national and generator must match exactly. For facility, the
   reported total is known to be inflated, so the check is instead:
   `rows_stored == distinct (period, facility)` and Σ capacity per day equals the
   generator grain. A mismatch on any route fails the run.
3. Cross-grain capacity check (national = Σ facility = Σ generator per day) is a cheap,
   strong data-quality signal → candidate for the "data quality event" extra.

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

## Authentication
The key is accepted in the `X-Api-Key` header (API Umbrella), verified 2026-11-28 with a
header-only request → 200. The client never puts it in the query string, so it can't leak
through logged URLs, proxy logs or exception messages.

**Lesson:** `DEMO_KEY` is shared and exhausted almost immediately; never use it in the pipeline.
