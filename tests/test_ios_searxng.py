"""Run with build/SearXNG/python/bin/python3 -B tests/test_ios_searxng.py."""

import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import ios_searxng


class EmbeddedSearchTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.cache = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.cache.cleanup)
        with patch.dict(os.environ):
            os.environ.pop("PATH", None)
            ios_searxng._app = ios_searxng.initialize(cls.cache.name)
        from searx.search.processors import PROCESSORS
        cls.processors = PROCESSORS

    def run_search(self, brave, duckduckgo):
        # Replace just the engine calls. The request traverses Flask and SearXNG.
        with patch.object(self.processors["brave"], "search", brave), \
                patch.object(self.processors["duckduckgo"], "search", duckduckgo):
            response = ios_searxng.search("Swift programming language", self.cache.name)
        return json.loads(response)["results"]

    def test_partial_outage_preserves_sources(self):
        from curl_cffi.requests.exceptions import Timeout
        from searx.extended_types import SXNG_Response

        def result(url, **kwargs):
            self.assertEqual(kwargs["data"]["q"], "Swift programming language")
            response = SXNG_Response()
            response.status_code = 200
            response.url = url
            response.content = b"""<div id="links"><div class="web-result">
                <h2><a href="https://www.swift.org/">Swift.org</a></h2>
                <a class="result__snippet">Fixture snippet</a></div></div>"""
            return response

        with patch("searx.network.post", side_effect=result), \
                patch("searx.network.get", side_effect=Timeout("fixture")):
            response = ios_searxng.search("Swift programming language", self.cache.name)
        actual = [(r["url"], r["title"], r["content"]) for r in json.loads(response)["results"]]
        self.assertEqual(actual, [("https://www.swift.org/", "Swift.org", "Fixture snippet")])

    def test_total_outage_is_reported(self):
        with self.assertRaisesRegex(RuntimeError, "Search engines unavailable"):
            self.run_search(engine_timeout("brave"), engine_timeout("duckduckgo"))

    def test_successful_search_can_be_empty(self):
        self.assertEqual(self.run_search(lambda *_: None, lambda *_: None), [])


def engine_timeout(name):
    def fail(query, params, container, start, timeout):
        container.add_unresponsive_engine(name, "timeout")
    return fail


if __name__ == "__main__":
    unittest.main()
