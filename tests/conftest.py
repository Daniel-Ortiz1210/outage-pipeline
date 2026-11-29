"""Test doubles: recorded EIA responses, a scripted transport and an in-memory S3."""

import base64
import hashlib
import json
from pathlib import Path

import pytest
from botocore.exceptions import ClientError

from outage_pipeline.common.eia import EiaClient, HttpResponse, TransportError

FIXTURES = Path(__file__).parent / "fixtures"


def fixture_response(name: str, headers: dict | None = None) -> HttpResponse:
    """Turn a recorded fixture ({status_code, body}) back into an HTTP response."""
    rec = json.loads((FIXTURES / f"{name}.json").read_text())
    body = rec["body"]
    raw = (
        body["_non_json_body"].encode()
        if isinstance(body, dict) and "_non_json_body" in body
        else json.dumps(body).encode()
    )
    return HttpResponse(rec["status_code"], headers or {}, raw)


def json_response(body: dict, status: int = 200, headers: dict | None = None) -> HttpResponse:
    return HttpResponse(status, headers or {}, json.dumps(body).encode())


def empty_page(total: int) -> HttpResponse:
    return json_response({"response": {"total": str(total), "data": []}})


class ScriptedTransport:
    """Returns (or raises) the scripted items in order and records each call."""

    def __init__(self, *script):
        self.script = list(script)
        self.calls: list[tuple[str, dict]] = []

    def __call__(self, url, headers, timeout):
        self.calls.append((url, headers))
        item = self.script.pop(0)
        if isinstance(item, Exception):
            raise item
        return item


class FakeS3:
    """Just enough of the S3 API: conditional put and checksum head."""

    def __init__(self):
        self.objects: dict[str, bytes] = {}

    def put_object(self, Bucket, Key, Body, IfNoneMatch=None, ChecksumSHA256=None, **_):
        if IfNoneMatch == "*" and Key in self.objects:
            raise ClientError(
                {"Error": {"Code": "PreconditionFailed", "Message": "exists"}}, "PutObject"
            )
        self.objects[Key] = Body
        return {}

    def head_object(self, Bucket, Key, ChecksumMode=None):
        body = self.objects[Key]
        return {"ChecksumSHA256": base64.b64encode(hashlib.sha256(body).digest()).decode()}


@pytest.fixture
def sleeps():
    return []


@pytest.fixture
def make_client(sleeps):
    def _make(*script):
        transport = ScriptedTransport(*script)
        client = EiaClient(api_key="test-key", transport=transport, sleep=sleeps.append)
        return client, transport

    return _make


TIMEOUT = TransportError("TimeoutError")
