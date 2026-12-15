#!/usr/bin/env python3
"""End-to-end smoke test for a running obsidian-headless-mcp container.

Runs the same OAuth flow Claude uses (dynamic client registration, PKCE,
password sign-in, approval, token exchange, refresh), checks that the sign-in
gate turns away everything else, and checks that obsidian-remote-mcp's tools
come through the gate in read-only mode and can read a note from the vault.

Usage: smoke_test.py BASE_URL PASSWORD NOTE_PATH NOTE_MARKER
Standard library only.
"""

import base64
import hashlib
import http.cookiejar
import json
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

BASE = sys.argv[1].rstrip("/")
PASSWORD = sys.argv[2]
NOTE_PATH = sys.argv[3]
NOTE_MARKER = sys.argv[4]
REDIRECT_URI = "https://claude.ai/api/mcp/auth_callback"

failures = []


def check(cond, msg):
    print(("PASS  " if cond else "FAIL  ") + msg)
    if not cond:
        failures.append(msg)
    return cond


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


jar = http.cookiejar.CookieJar()
opener = urllib.request.build_opener(
    urllib.request.HTTPCookieProcessor(jar), NoRedirect()
)


def request(method, path, body=None, headers=None, form=False):
    url = path if path.startswith("http") else BASE + path
    data = None
    headers = dict(headers or {})
    if body is not None:
        if form:
            data = urllib.parse.urlencode(body).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        else:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        resp = opener.open(req, timeout=30)
    except urllib.error.HTTPError as e:
        resp = e
    # resp.headers is case-insensitive (Go sends "Www-Authenticate")
    return resp.status, resp.headers, resp.read().decode("utf-8", "replace")


def location(headers):
    loc = headers.get("Location") or ""
    return urllib.parse.urljoin(BASE + "/", loc)


def mcp_payload(text):
    """Return the JSON-RPC message from a JSON or SSE response body."""
    text = text.strip()
    if text.startswith("{"):
        return json.loads(text)
    for line in text.splitlines():
        if line.startswith("data:"):
            return json.loads(line[5:].strip())
    raise ValueError("no JSON-RPC message in response: " + text[:200])


def find_key(obj, key):
    """Find key anywhere in obj, also inside text fields that hold JSON."""
    if isinstance(obj, dict):
        if key in obj:
            return obj[key]
        values = obj.values()
    elif isinstance(obj, list):
        values = obj
    elif isinstance(obj, str) and obj.lstrip().startswith("{"):
        try:
            return find_key(json.loads(obj), key)
        except ValueError:
            return None
    else:
        return None
    for v in values:
        found = find_key(v, key)
        if found is not None:
            return found
    return None


MCP_HEADERS = {"Accept": "application/json, text/event-stream"}
INIT = {
    "jsonrpc": "2.0",
    "id": 1,
    "method": "initialize",
    "params": {
        "protocolVersion": "2025-06-18",
        "capabilities": {},
        "clientInfo": {"name": "smoke-test", "version": "1"},
    },
}

# --- Discovery ---------------------------------------------------------------
status, _, body = request("GET", "/.well-known/oauth-authorization-server")
check(status == 200, "authorization server metadata is served")
meta = json.loads(body) if status == 200 else {}
check(meta.get("issuer", "").rstrip("/") == BASE, "issuer matches EXTERNAL_URL")
check("S256" in meta.get("code_challenge_methods_supported", []), "PKCE S256 advertised")
check("plain" not in meta.get("code_challenge_methods_supported", []), "PKCE plain not advertised")

status, _, _ = request("GET", "/.well-known/oauth-protected-resource")
check(status == 200, "protected resource metadata is served")

# --- The gate turns away unauthenticated requests --------------------------------
status, headers, _ = request("POST", "/mcp", INIT, MCP_HEADERS)
check(status == 401, "/mcp without a token returns 401")
check("resource_metadata" in headers.get("WWW-Authenticate", ""), "401 carries WWW-Authenticate with resource metadata")

status, _, _ = request("POST", "/mcp", INIT, {**MCP_HEADERS, "Authorization": "Bearer not-a-token"})
check(status == 401, "/mcp with a garbage token returns 401")

status, _, _ = request("GET", "/", None)
check(status in (401, 404), "/ is not served without a token")

# --- Dynamic client registration ---------------------------------------------
status, _, _ = request("POST", "/.idp/register", {
    "redirect_uris": ["http://evil.example/cb"],
    "token_endpoint_auth_method": "none",
})
check(status == 400, "registration rejects a non-HTTPS, non-loopback redirect URI")

status, _, body = request("POST", "/.idp/register", {
    "client_name": "smoke-test",
    "redirect_uris": [REDIRECT_URI],
    "token_endpoint_auth_method": "none",
    "grant_types": ["authorization_code", "refresh_token"],
    "response_types": ["code"],
})
check(status in (200, 201), "registration accepts a claude.ai-style client")
client_id = json.loads(body).get("client_id", "") if status in (200, 201) else ""
check(bool(client_id), "registration returns a client_id")

# --- Authorization with PKCE, wrong then right password ----------------------------
verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = secrets.token_urlsafe(16)
q = urllib.parse.urlencode({
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": REDIRECT_URI,
    "code_challenge": challenge,
    "code_challenge_method": "S256",
    "state": state,
})
status, headers, _ = request("GET", "/.idp/auth?" + q)
consent_url = location(headers)
check(status == 302 and consent_url.startswith(BASE + "/.idp/auth/"), "authorization request is accepted")

status, headers, _ = request("GET", consent_url)
login_url = location(headers)
check(status == 302 and "/.auth/login" in login_url, "approval page requires sign-in first")
rd = urllib.parse.parse_qs(urllib.parse.urlparse(login_url).query).get("rd", [""])[0]

status, _, body = request("POST", "/.auth/login", {"password": "wrong-password", "rd": rd}, form=True)
check(status == 400 and "Invalid password" in body, "wrong password is rejected")

status, _, body = request("GET", consent_url)
check(status == 302, "approval page is still locked after a wrong password")

status, headers, _ = request("POST", "/.auth/login", {"password": PASSWORD, "rd": rd}, form=True)
check(status == 302 and location(headers) == BASE + rd, "right password signs in and returns to the approval page")

status, _, body = request("GET", consent_url)
check(status == 200 and REDIRECT_URI in body, "approval page shows the redirect address")

status, headers, _ = request("POST", consent_url, {}, form=True)
cb = location(headers)
check(status in (302, 303) and cb.startswith(REDIRECT_URI), "approval redirects to the client")
cb_q = urllib.parse.parse_qs(urllib.parse.urlparse(cb).query)
code = cb_q.get("code", [""])[0]
check(bool(code), "approval returns an authorization code")
check(cb_q.get("state", [""])[0] == state, "state is echoed back")

# --- Authorization without PKCE never yields a code ----------------------------------
# The proxy checks PKCE when the approval is submitted, so walk all the way through.
q = urllib.parse.urlencode({
    "response_type": "code",
    "client_id": client_id,
    "redirect_uri": REDIRECT_URI,
    "state": secrets.token_urlsafe(16),
})
_, headers, _ = request("GET", "/.idp/auth?" + q)
nopkce_url = location(headers)
if nopkce_url.startswith(BASE + "/.idp/auth/"):
    _, headers, _ = request("POST", nopkce_url, {}, form=True)
    nopkce_url = location(headers)
nopkce_q = urllib.parse.parse_qs(urllib.parse.urlparse(nopkce_url).query)
check("code" not in nopkce_q and "error" in nopkce_q, "authorization without PKCE ends in an error, never a code")

# --- Token exchange --------------------------------------------------------------
status, _, body = request("POST", "/.idp/token", {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": REDIRECT_URI,
    "client_id": client_id,
    "code_verifier": "wrong-" + verifier,
}, form=True)
check(status == 400, "token exchange with the wrong PKCE verifier is refused")

# A failed exchange may burn the code, so run a second authorization for the real one.
verifier = secrets.token_urlsafe(48)
challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
state = secrets.token_urlsafe(16)
q = urllib.parse.urlencode({
    "response_type": "code", "client_id": client_id, "redirect_uri": REDIRECT_URI,
    "code_challenge": challenge, "code_challenge_method": "S256", "state": state,
})
_, headers, _ = request("GET", "/.idp/auth?" + q)
consent_url = location(headers)
_, headers, _ = request("POST", consent_url, {}, form=True)
code = urllib.parse.parse_qs(urllib.parse.urlparse(location(headers)).query).get("code", [""])[0]

status, _, body = request("POST", "/.idp/token", {
    "grant_type": "authorization_code",
    "code": code,
    "redirect_uri": REDIRECT_URI,
    "client_id": client_id,
    "code_verifier": verifier,
}, form=True)
check(status == 200, "token exchange succeeds")
tokens = json.loads(body) if status == 200 else {}
access = tokens.get("access_token", "")
refresh = tokens.get("refresh_token", "")
check(bool(access) and bool(refresh), "access and refresh tokens are issued")

# --- MCP through the gate ----------------------------------------------------------
tampered = access[:-4] + ("AAAA" if not access.endswith("AAAA") else "BBBB")
status, _, _ = request("POST", "/mcp", INIT, {**MCP_HEADERS, "Authorization": "Bearer " + tampered})
check(status == 401, "a tampered token is refused")

auth = {**MCP_HEADERS, "Authorization": "Bearer " + access}
status, headers, body = request("POST", "/mcp", INIT, auth)
check(status == 200, "MCP initialize succeeds with a valid token")
session_id = headers.get("Mcp-Session-Id")
if session_id:
    auth["Mcp-Session-Id"] = session_id
try:
    init = mcp_payload(body)
    check("result" in init, "initialize returns a result")
except Exception as e:  # noqa: BLE001
    check(False, f"initialize response parses ({e})")

request("POST", "/mcp", {"jsonrpc": "2.0", "method": "notifications/initialized"}, auth)

status, _, body = request("POST", "/mcp", {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}, auth)
names = []
try:
    names = [t["name"] for t in mcp_payload(body)["result"]["tools"]]
except Exception as e:  # noqa: BLE001
    check(False, f"tools/list parses ({e})")
print("      tools: " + ", ".join(sorted(names)))
check("vault_read" in names and "vault_search_title" in names, "obsidian-remote-mcp tools come through the gate")
# vault_move stays listed in read-only mode on purpose (it can plan a move), but must refuse
# to write; that's checked below.
check(not any(n in names for n in ("vault_create", "vault_edit", "vault_update", "vault_trash")),
      "no write-only tools in read-only mode")

status, _, body = request("POST", "/mcp", {
    "jsonrpc": "2.0", "id": 3, "method": "tools/call",
    "params": {"name": "vault_read", "arguments": {"path": NOTE_PATH}},
}, auth)
try:
    result = mcp_payload(body).get("result", {})
    check(not result.get("isError"), "vault_read call succeeds")
    check(NOTE_MARKER in json.dumps(result), "vault_read returns the note from the vault")
except Exception as e:  # noqa: BLE001
    check(False, f"vault_read call parses ({e})")

status, _, body = request("POST", "/mcp", {
    "jsonrpc": "2.0", "id": 4, "method": "tools/call",
    "params": {"name": "vault_move", "arguments": {
        "source": NOTE_PATH, "destination": "Smoke/Moved.md", "dry_run": False}},
}, auth)
try:
    result = mcp_payload(body)
    refused = "error" in result or result.get("result", {}).get("isError")
    check(bool(refused), "a real vault_move is refused in read-only mode")
except Exception as e:  # noqa: BLE001
    check(False, f"vault_move call parses ({e})")
status, _, body = request("POST", "/mcp", {
    "jsonrpc": "2.0", "id": 5, "method": "tools/call",
    "params": {"name": "vault_read", "arguments": {"path": NOTE_PATH}},
}, auth)
try:
    check(NOTE_MARKER in json.dumps(mcp_payload(body).get("result", {})), "the note is still in place")
except Exception as e:  # noqa: BLE001
    check(False, f"vault_read after move parses ({e})")

# --- Refresh token rotation --------------------------------------------------------
status, _, body = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id,
}, form=True)
check(status == 200, "refresh token grant succeeds")
new_refresh = json.loads(body).get("refresh_token", "") if status == 200 else ""
check(bool(new_refresh) and new_refresh != refresh, "refresh returns a new refresh token")

# A rotated refresh token may be retried for 60 seconds (REFRESH_TOKEN_GRACE_PERIOD),
# so a retry that crosses the rotation doesn't sign Claude out. After that, reuse
# counts as theft and the whole grant is revoked.
print("      waiting 65s for the refresh grace period to pass")
time.sleep(65)
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": refresh, "client_id": client_id,
}, form=True)
check(status in (400, 401), "a used refresh token is refused after the grace period")
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "refresh_token", "refresh_token": new_refresh, "client_id": client_id,
}, form=True)
check(status in (400, 401), "reuse revokes the newer refresh token too")

# Access tokens are signed JWTs checked without a lookup, so revocation can't reach
# them; they simply expire after 24 hours. Report it rather than fail on it.
status, _, _ = request("POST", "/mcp", {"jsonrpc": "2.0", "id": 9, "method": "tools/list"}, auth)
print(f"INFO  access token after grant revocation: HTTP {status}"
      + (" (still valid until it expires)" if status == 200 else ""))

# Last, because reusing a code makes the server revoke the tokens it issued.
status, _, _ = request("POST", "/.idp/token", {
    "grant_type": "authorization_code", "code": code, "redirect_uri": REDIRECT_URI,
    "client_id": client_id, "code_verifier": verifier,
}, form=True)
check(status == 400, "an authorization code works only once")

print()
if failures:
    print(f"{len(failures)} check(s) failed")
    sys.exit(1)
print("All checks passed")
