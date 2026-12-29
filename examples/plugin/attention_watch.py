#!/usr/bin/env python3
"""Minimal third-party watcher: poll approval requests and active Grok bots."""
import json, os, sys, time, urllib.request

base = "http://127.0.0.1:18420"
once = "--once" in sys.argv
args = [item for item in sys.argv[1:] if item != "--once"]
if args:
    base = args[0]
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

def tick():
    activities = get("/v1/activities?status=needs_attention")
    board = get("/v1/grok/board")
    requests = activities.get("data", {}).get("requests", [])
    bots = [bot for bot in board.get("data", {}).get("bots", []) if bot.get("status") == "active"]
    if requests:
        print(f"ALERT approval needed: {len(requests)}")
    if bots:
        print("ALERT active Grok bots: " + ", ".join(bot.get("name", bot.get("id", "?")) for bot in bots))
    if not requests and not bots:
        print("idle")

if once:
    tick()
else:
    while True:
        tick()
        time.sleep(1)
