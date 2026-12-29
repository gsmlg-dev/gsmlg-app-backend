#!/usr/bin/env python3
"""Run a live, bounded check through the mobile API vhost with a dedicated test account."""
import argparse
import http.client
import ipaddress
import json
import os
import ssl
import sys
import time
from urllib.parse import urlsplit

LIMIT = 4 * 1024 * 1024
API = "/api/v1"
PROMPT = "Reply with the word OK."
# Synthetic one-pixel image. Never upload personal files in a deployment check.
PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="


class CheckError(Exception):
    pass


def check(value, message):
    if not value:
        raise CheckError(message)


def connection(origin):
    url = urlsplit(origin)
    check(url.scheme == "https" and url.hostname and url.username is None
          and url.path in ("", "/") and not url.query and not url.fragment
          and url.port != 0 and "\\" not in origin
          and not any(c.isspace() for c in origin), "Expected an HTTPS origin without a path")
    return http.client.HTTPSConnection(url.hostname, url.port or 443, timeout=130,
                                       context=ssl.create_default_context())


def events(raw):
    """Collect multiline SSE records. Require a proper terminal event at the call site."""
    lines = []
    for line in raw.decode("utf-8").splitlines():
        if line.startswith("data:"):
            lines.append(line[5:].lstrip(" "))
        elif not line and lines:
            payload = "\n".join(lines)
            lines = []
            if payload == "[DONE]":
                yield payload
            else:
                obj = json.loads(payload)
                check(isinstance(obj, dict) and "error" not in obj, "Stream error")
                yield obj
    check(not lines, "Truncated SSE frame")


def request(origin, path, *, token=None, body=None, expected=200, stream=False):
    conn = connection(origin)
    headers = {"Accept": "text/event-stream" if stream else "application/json"}
    if token:
        headers["Authorization"] = "Bearer " + token
    if body is not None:
        headers["Content-Type"] = "application/json"
    try:
        conn.request("GET" if body is None else "POST", path,
                     None if body is None else json.dumps(body).encode(), headers)
        response = conn.getresponse()
        check(response.status == expected, f"{path} returned HTTP {response.status}")
        if expected != 200:
            return None
        mime = response.getheader("Content-Type", "").split(";")[0].strip()
        check(mime == ("text/event-stream" if stream else "application/json"),
              f"{path} has an unexpected content type")
        raw = response.read(LIMIT + 1)
        check(len(raw) <= LIMIT, f"{path} response too large")
        return list(events(raw)) if stream else json.loads(raw)
    finally:
        conn.close()


def usage_changed(call, before, requests, tokens):
    for delay in (0, 1, 2, 4, 8):
        time.sleep(delay)
        after = call("/usage")
        if (after["total_requests"] - before["total_requests"] >= requests
                and after["total_tokens"] - before["total_tokens"] >= tokens):
            return
    raise CheckError("Usage counters did not include completed calls within 15 seconds")


def chat(call, model):
    frames = call("/chat/completions", stream=True, body={
        "stream": True, "model": model, "max_tokens": 128,
        "stream_options": {"include_usage": True},
        "messages": [{"role": "user", "content": PROMPT}],
    })
    check(frames and frames[-1] == "[DONE]" and "[DONE]" not in frames[:-1],
          "Missing or early Chat terminator")
    text = [c.get("delta", {}).get("content")
            for f in frames[:-1] for c in f.get("choices", [])]
    check(any(isinstance(s, str) and s.strip() for s in text), "Chat returned no text")
    total = max(((f.get("usage") or {}).get("total_tokens", 0) for f in frames[:-1]), default=0)
    check(total > 0, "Chat stream omitted token usage")
    return total


def responses(call, model, stream):
    data = call("/responses", stream=stream, body={
        "model": model, "input": PROMPT, "store": False,
        "stream": stream, "max_output_tokens": 128,
    })
    if stream:
        check(data and isinstance(data[-1], dict)
              and data[-1].get("type") == "response.completed", "Incomplete Responses stream")
        data = data[-1]["response"]
    check(data.get("status") == "completed" and data.get("store") is not True,
          "Expected a completed stateless response")
    tokens = data["usage"]["total_tokens"]
    check(tokens > 0, "Missing Responses token usage")
    return tokens


def lookups(call, services, dns, ip):
    if dns:
        name, expected = dns
        check("dns" in services, "DNS not enabled")
        expected = str(ipaddress.IPv4Address(expected))
        reply = call("/lookup/dns", body={"query": name, "type": "A"})
        check(reply["type"] == "A" and isinstance(reply["data"], list)
              and expected in reply["data"], "DNS answer did not contain the expected address")
        print("PASS DNS A record")
    if ip:
        address, country = ip
        check("ip_location" in services, "IP location not enabled")
        check(len(country) == 2 and country.isascii() and country.isalpha(),
              "Expected a two-letter country code")
        data = call("/lookup/ip", body={"query": str(ipaddress.ip_address(address))})["data"]
        check(isinstance(data, dict) and (data.get("country") or {}).get("iso_code") == country.upper(),
              "Unexpected IP location")
        print("PASS IP country lookup")


def run(args):
    email = os.environ.get("GSMLG_BACKEND_TEST_EMAIL")
    password = os.environ.get("GSMLG_BACKEND_TEST_PASSWORD")
    check(email and password, "The two GSMLG_BACKEND_TEST_ account variables are required")
    origin = args.origin
    for path in ["/", "/live/websocket", API + "/agents"]:
        request(origin, path, expected=404)
    check(request(origin, API + "/config")["api_version"] == 1, "Unsupported API version")
    request(origin, API + "/me", expected=401)
    session = request(origin, API + "/auth/login",
                      body={"email": email, "password": password, "device_name": "API acceptance"})
    try:
        old = session
        session = request(origin, API + "/auth/refresh",
                          body={"refresh_token": old["refresh_token"]})
        check(old["account_id"] == session["account_id"] and old["device_id"] == session["device_id"]
              and old["access_token"] != session["access_token"]
              and old["refresh_token"] != session["refresh_token"], "Unexpected session rotation")
        request(origin, API + "/me", token=old["access_token"], expected=401)

        def call(path, **opts):
            return request(origin, API + path, token=session["access_token"], **opts)

        check(call("/me")["id"] == session["account_id"], "Wrong account")
        check(any(d["id"] == session["device_id"] for d in call("/devices")["data"]),
              "Device session not found")
        services = call("/capabilities")["services"]
        check({"chat_completions", "models", "usage"}.issubset(services), "Missing App services")
        check(args.model in {m["id"] for m in call("/models?api=chat_completions")["data"]},
              "Chat model unavailable")
        print("PASS API-only HTTPS, login, rotation, device and discovery")
        lookups(call, services, args.dns, args.ip)
        before = call("/usage")
        tokens = chat(call, args.model)
        count = 1
        print("PASS Chat SSE, text, usage and [DONE]")
        if args.responses_model:
            check("responses" in services, "Responses not available")
            for stream in [False, True]:
                tokens += responses(call, args.responses_model, stream)
                count += 1
            print("PASS Responses JSON and SSE")
        if args.ocr:
            check("ocr" in services, "OCR not enabled")
            body = {"image": "data:image/png;base64," + PNG}
            check(isinstance(call("/ocr", body=body).get("content"), str), "Invalid OCR result")
            count += 1
            print("PASS OCR transport with a synthetic PNG")
        usage_changed(call, before, count, tokens)
        print(f"PASS usage for {count} requests and at least {tokens} tokens")
    finally:
        request(origin, API + "/auth/logout", token=session["access_token"], body={}, expected=204)
    request(origin, API + "/me", token=session["access_token"], expected=401)
    request(origin, API + "/auth/refresh", body={"refresh_token": session["refresh_token"]},
            expected=401)
    print("PASS logout invalidated both credentials")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--origin", required=True)
    parser.add_argument("--model", required=True, help="Exact verified Chat Completions model")
    parser.add_argument("--responses-model", help="Optional native Responses model")
    parser.add_argument("--ocr", action="store_true", help="Send a synthetic PNG to the OCR model")
    parser.add_argument("--dns", nargs=2, metavar=("NAME", "EXPECTED_IPV4"),
                        help="Check a known A record against the configured resolver")
    parser.add_argument("--ip", nargs=2, metavar=("ADDRESS", "EXPECTED_COUNTRY"),
                        help="Check a known IP against the mounted MMDB")
    try:
        run(parser.parse_args())
    except CheckError as error:
        sys.exit("FAIL " + str(error))
    except (OSError, http.client.HTTPException, KeyError, ValueError, TypeError, AttributeError) as error:
        sys.exit("FAIL connection or protocol error (" + type(error).__name__ + ")")
