#!/usr/bin/env python3
import json, os, sys, urllib.request

base = sys.argv[1] if len(sys.argv) > 1 else "http://127.0.0.1:18420"
token = os.environ.get("PACER_AUTH_TOKEN")

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


client = urllib.request.build_opener(NoRedirect)


def get(path):
    req = urllib.request.Request(base + path)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with client.open(req, timeout=5) as response:
        return json.load(response)

health = get("/v1/health")
activities = get("/v1/activities?status=needs_attention")
board = get("/v1/grok/board")
print(json.dumps({"health": health, "attention": activities, "grok": board}, indent=2))
if not health.get("ok"):
    raise SystemExit(1)
