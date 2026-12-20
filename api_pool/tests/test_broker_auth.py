"""Synthetic credentials and fixtures only; never send a provider request."""
import os
from pathlib import Path
import unittest
from tempfile import TemporaryDirectory
from unittest.mock import patch

from flask import Flask

from api_pool import app as broker, auth
from test_searxng_adapter import _load_engine_module


class TestBrokerAuth(unittest.TestCase):
    def test_persisted_credential_and_missing_invalid_or_valid_client(self):
        with TemporaryDirectory() as tmp, patch.dict(os.environ, {
            "SEARXNG_BROKER_TOKEN_FILE": str(Path(tmp) / "broker.token"),
        }):
            self.assertIsNone(auth.read_token())
            auth.ensure_token()
            credential = auth.read_token()
            self.assertTrue(auth.TOKEN_PATTERN.fullmatch(credential))
            auth.ensure_token()
            self.assertEqual(credential, auth.read_token())
            client = broker.app.test_client()
            result = {"results": [{"title": "fixture"}], "attempts": []}
            with patch.object(broker, "_run_api_search", return_value=result) as paid:
                self.assertEqual(client.get("/search?q=fixture").status_code, 401)
                self.assertEqual(client.post("/search", json={"query": "fixture"}, headers={
                    "Authorization": "Bearer " + "x" * 43,
                }).status_code, 401)
                paid.assert_not_called()
                self.assertEqual(client.get("/search?q=fixture", headers={
                    "Authorization": "Bearer " + credential,
                }).status_code, 200)
                paid.assert_called_once()

    def test_engine_uses_authenticated_direct_connection_only(self):
        engine = _load_engine_module()
        flask = Flask(__name__)
        credential = "A" * 43
        header = {"Authorization": "Bearer " + credential}
        with patch.object(auth, "read_token", return_value=credential), patch.object(engine, "HTTPConnection") as connection:
            with flask.test_request_context():
                engine.search("fixture", {})
                connection.assert_not_called()
            with flask.test_request_context(headers=header), patch.object(engine, "broker_url", "http://example.invalid/search"):
                engine.search("fixture", {})
                connection.assert_not_called()
            with flask.test_request_context(headers=header):
                wire = connection.return_value
                wire.getresponse.return_value.status = 302
                engine.search("fixture", {})
                connection.assert_called_once_with("127.0.0.1", 8890, timeout=20)
                wire.request.assert_called_once()
                self.assertEqual(wire.request.call_args.kwargs["headers"]["Authorization"], header["Authorization"])
                self.assertIn(b'"query": "fixture"', wire.request.call_args.kwargs["body"])
                self.assertEqual(wire.request.call_args.kwargs["headers"]["Content-Type"], "application/json")
                wire.close.assert_called_once()
