"""CloudWatch Embedded Metric Format (EMF): one JSON line on stdout per metric
set. Lambda ships stdout to CloudWatch Logs, which extracts the metrics: no
PutMetricData calls, no extra permissions, and the numbers sit next to the logs.
"""

from __future__ import annotations

import json
import os
import time

NAMESPACE = "OutagePipeline"


def emf_line(metrics: dict[str, float], dimensions: dict[str, str], unit: str = "Count") -> str:
    return json.dumps(
        {
            "_aws": {
                "Timestamp": int(time.time() * 1000),
                "CloudWatchMetrics": [
                    {
                        "Namespace": NAMESPACE,
                        "Dimensions": [sorted(dimensions)],
                        "Metrics": [{"Name": n, "Unit": unit} for n in metrics],
                    }
                ],
            },
            **dimensions,
            **metrics,
        },
        separators=(",", ":"),
    )


def emit(metrics: dict[str, float], **dimensions: str) -> None:
    """Emit counts for this deployment (op-<tenant>-<env>) plus extra dimensions."""
    dims = {"deployment": os.environ.get("DEPLOYMENT", "local"), **dimensions}
    print(emf_line(metrics, dims), flush=True)  # noqa: T201 - stdout is the EMF transport
