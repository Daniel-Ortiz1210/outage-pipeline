import json

from outage_pipeline.common.metrics import NAMESPACE, emf_line


def test_emf_line_declares_every_metric_and_dimension():
    doc = json.loads(emf_line({"RowsStored": 7}, {"deployment": "op-acme-dev", "route": "us"}))
    spec = doc["_aws"]["CloudWatchMetrics"][0]
    assert spec["Namespace"] == NAMESPACE
    assert spec["Dimensions"] == [["deployment", "route"]]
    assert spec["Metrics"] == [{"Name": "RowsStored", "Unit": "Count"}]
    assert doc["RowsStored"] == 7 and doc["route"] == "us" and doc["deployment"] == "op-acme-dev"
