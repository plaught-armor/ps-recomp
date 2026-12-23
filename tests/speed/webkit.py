#!/usr/bin/env python3
"""The speed page in WebKitGTK, which has no WebGPU: it must say so, offer
nothing it cannot do and fit a phone's width.

    xvfb-run -a python3 tests/speed/webkit.py <web/speed/build.sh's out dir> <shot.png>

Needs WebKitWebDriver and WebKitGTK's MiniBrowser (BROWSER=<path>). It is
Safari's engine on Linux, not an iPhone."""
import base64
import functools
import http.server
import json
import os
import subprocess
import sys
import threading
import time
import urllib.request

page, shot = sys.argv[1:3]
browser = os.environ.get("BROWSER", "/usr/lib/x86_64-linux-gnu/webkit2gtk-4.1/MiniBrowser")


class Quiet(http.server.SimpleHTTPRequestHandler):
	def log_message(self, *a):
		pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(Quiet, directory=page))
threading.Thread(target=server.serve_forever, daemon=True).start()
port = 4461
driver = subprocess.Popen(["WebKitWebDriver", f"--port={port}"])


def call(method, path, body=None):
	r = urllib.request.Request(f"http://127.0.0.1:{port}{path}", method=method, data=None if body is None else json.dumps(body).encode(), headers={"Content-Type": "application/json"})
	return json.load(urllib.request.urlopen(r, timeout=120))["value"]


try:
	time.sleep(1)
	s = "/session/" + call("POST", "/session", {"capabilities": {"alwaysMatch": {"webkitgtk:browserOptions": {"binary": browser, "args": ["--automation"]}}}})["sessionId"]
	call("POST", s + "/window/rect", {"width": 400, "height": 860})
	call("POST", s + "/url", {"url": f"http://127.0.0.1:{server.server_port}/index.html"})
	time.sleep(2)
	got = call("POST", s + "/execute/sync", {"script": """const t = (i) => document.getElementById(i).textContent;
		return {gpu: "gpu" in navigator, verdict: t("verdict"), why: t("why"), text: t("text"), start: document.getElementById("start").disabled,
			heat: !document.getElementById("heat").hidden, over: document.documentElement.scrollWidth - innerWidth, width: innerWidth}""", "args": []})
	with open(shot, "wb") as f:
		f.write(base64.b64decode(call("GET", s + "/screenshot")))
	call("DELETE", s)
finally:
	driver.terminate()
	server.shutdown()
print(json.dumps(got, indent=1))
ok = not got["gpu"] and "could not be tested" in got["verdict"] and got["start"] and not got["heat"] and got["over"] <= 0 and "Browser: WebKit" in got["text"]
print("ok" if ok else "FAIL")
sys.exit(0 if ok else 1)
