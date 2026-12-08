# Created by Sébastien DAGUIN
"""Run SearXNG inside the iOS interpreter, without a process or HTTP listener."""

import json
import logging
import os
from pathlib import Path
import secrets


ENGINES = {
    "general": ("duckduckgo", "brave"),
    "news": ("bing news", "reuters", "readerfunded"),
}


def initialize(cache_directory):
    root = Path(cache_directory)
    root.mkdir(parents=True, exist_ok=True)
    os.environ["XDG_CACHE_HOME"] = str(root)
    os.environ["XDG_CONFIG_HOME"] = str(root)
    # Native app launches can omit PATH. SearXNG reads it even with frozen version metadata.
    os.environ.setdefault("PATH", os.defpath)
    settings = root / "settings.yml"
    settings.write_text("""use_default_settings:
  engines:
    keep_only: %s
engines:
  - name: readerfunded
    inactive: false
    categories: [news]
general:
  debug: false
  enable_metrics: false
server:
  secret_key: "%s"
  limiter: false
  public_instance: false
  image_proxy: false
search:
  formats: [json]
  safe_search: 2
outgoing:
  request_timeout: 5.0
  max_request_timeout: 10.0
""" % (json.dumps([name for engines in ENGINES.values() for name in engines]), secrets.token_hex(32)))
    os.environ["SEARXNG_SETTINGS_PATH"] = str(settings)
    import certifi
    os.environ["SSL_CERT_FILE"] = certifi.where()
    logging.disable(logging.CRITICAL)
    from searx.webapp import app
    return app


_app = None


def search(query, cache_directory, time_range="", category="general"):
    if time_range not in ("", "day", "week", "month", "year") or category not in ENGINES:
        raise ValueError("Invalid search options")
    parameters = {"q": query, "format": "json", "categories": category}
    if time_range:
        parameters["time_range"] = time_range
    global _app
    if _app is None:
        _app = initialize(cache_directory)
    # Flask's WSGI client invokes the real search pipeline without opening a socket.
    with _app.test_client() as client:
        response = client.get("/search", query_string=parameters)
        if response.status_code != 200 or response.mimetype != "application/json":
            raise RuntimeError("SearXNG search failed")
        if len(response.data) > 2 * 1024 * 1024:
            raise ValueError("SearXNG response too large")
        payload = response.get_json()
        results = payload["results"]
        if not results:
            unavailable = dict(payload.get("unresponsive_engines", []))
            if all(name in unavailable for name in ENGINES[category]):
                if all(unavailable[name].lower().endswith("timeout") for name in ENGINES[category]):
                    raise TimeoutError("Search engines timed out")
                raise RuntimeError("Search engines unavailable")
        return json.dumps({"results": results}, ensure_ascii=False)
