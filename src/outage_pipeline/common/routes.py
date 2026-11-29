"""The three EIA nuclear-outage routes and what identifies a row in each."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Route:
    name: str  # short name used in S3 keys, logs and the state machine
    path: str  # EIA API v2 route
    natural_key: tuple[str, ...]  # columns that identify one row
    # The API's response.total is known to be wrong on the facility route (it
    # reports the generator count), so that route can't reconcile on equality.
    # See docs/eia-api.md.
    total_is_reliable: bool = True


ROUTES: dict[str, Route] = {
    r.name: r
    for r in (
        Route("us", "nuclear-outages/us-nuclear-outages", ("period",)),
        Route(
            "facility",
            "nuclear-outages/facility-nuclear-outages",
            ("period", "facility"),
            total_is_reliable=False,
        ),
        Route(
            "generator",
            "nuclear-outages/generator-nuclear-outages",
            ("period", "facility", "generator"),
        ),
    )
}

MEASURES = ("capacity", "outage", "percentOutage")
