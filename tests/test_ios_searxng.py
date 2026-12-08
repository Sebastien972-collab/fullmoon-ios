"""Run with build/SearXNG/python/bin/python3 -B tests/test_ios_searxng.py."""

from datetime import datetime, timezone
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.parse import parse_qs, urlparse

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

    def test_news_window_reaches_engines_and_preserves_provider_dates(self):
        from searx.extended_types import SXNG_Response

        published = datetime.now(timezone.utc).replace(microsecond=0)
        requests = []

        def result(url, **kwargs):
            requests.append(str(url))
            response = SXNG_Response()
            response.status_code = 200
            response.url = url
            host = urlparse(str(url)).hostname
            if host == "www.reuters.com":
                article = {"canonical_url": "/world/fixture", "web": "Reuters fixture",
                           "description": "A dated report", "display_time": published.isoformat()}
                response.content = json.dumps({"result": {"articles": [article]}}).encode()
            elif host == "readerfunded.com":
                articles = [
                    {"url": "https://independent.example/story", "title": "Community report",
                     "published": published.isoformat()},
                    {"url": "https://weekly.example/story", "title": "Unknown date",
                     "published": "not a date"},
                ]
                response.content = json.dumps({"results": articles}).encode()
            else:
                response.content = b"""<div class="newsitem"><a class="title"
                    href="https://publisher.example/fixture">Independent fixture</a></div>"""
            return response

        with patch("searx.network.get", side_effect=result):
            data = ios_searxng.search("international", self.cache.name, "day", "news")

        by_host = {urlparse(url).hostname: parse_qs(urlparse(url).query) for url in requests}
        self.assertEqual(set(by_host), {"www.bing.com", "www.reuters.com", "readerfunded.com"})
        self.assertEqual(by_host["readerfunded.com"]["t"], ["day"])
        self.assertIn("qft", by_host["www.bing.com"])
        start = json.loads(by_host["www.reuters.com"]["query"][0])["start_date"]
        elapsed = datetime.now() - datetime.fromisoformat(start)
        self.assertAlmostEqual(elapsed.total_seconds(), 86400, delta=120)
        rows = {r["title"]: r for r in json.loads(data)["results"]}
        self.assertEqual(set(rows), {"Independent fixture", "Reuters fixture", "Community report", "Unknown date"})
        for title in ("Community report", "Reuters fixture"):
            self.assertEqual(datetime.fromisoformat(rows[title]["publishedDate"]), published)
        self.assertFalse(rows["Unknown date"].get("publishedDate"))
        self.assertFalse(rows["Independent fixture"].get("publishedDate"))

    def test_total_timeout_is_reported(self):
        with self.assertRaises(TimeoutError):
            self.run_search(engine_timeout("brave"), engine_timeout("duckduckgo"))

    def test_news_outage_only_counts_the_requested_engines(self):
        def blocked(name):
            def fail(query, params, container, start, timeout):
                container.add_unresponsive_engine(name, "CAPTCHA")
            return fail

        with (
            patch.object(self.processors["reuters"], "search", blocked("reuters")),
            patch.object(self.processors["bing news"], "search", blocked("bing news")),
            patch.object(self.processors["readerfunded"], "search", blocked("readerfunded")),
            self.assertRaisesRegex(RuntimeError, "Search engines unavailable"),
        ):
            ios_searxng.search("news", self.cache.name, "day", "news")

    def test_successful_search_can_be_empty(self):
        self.assertEqual(self.run_search(lambda *_: None, lambda *_: None), [])


def engine_timeout(name):
    def fail(query, params, container, start, timeout):
        container.add_unresponsive_engine(name, "timeout")
    return fail


if __name__ == "__main__":
    unittest.main()
