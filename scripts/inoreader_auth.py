#!/usr/bin/env python3
"""One-time OAuth 2.0 helper for QuickRSS Inoreader integration.

Runs a temporary localhost callback server, exchanges the authorization code
for access and refresh tokens, and writes a KOReader LuaSettings-compatible
`inoreader.lua` file (with chmod 600) that you copy to `koreader/quickrss/`.

Uses only the Python 3 standard library.
"""

import argparse
import getpass
import html
import http.server
import json
import os
import secrets
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import webbrowser

AUTH_URL = "https://www.inoreader.com/oauth2/auth"
TOKEN_URL = "https://www.inoreader.com/oauth2/token"
DEFAULT_PORT = 8765
DEFAULT_OUTPUT = "inoreader.lua"


def lua_escape(value: str) -> str:
    """Escape a string for safe inclusion inside a double-quoted Lua literal."""
    return (
        value.replace("\\", "\\\\")
        .replace('"', '\\"')
        .replace("\n", "\\n")
        .replace("\r", "\\r")
        .replace("\0", "\\0")
    )


def format_lua_settings(client_id: str, client_secret: str, access_token: str,
                        refresh_token: str, expires_at: int) -> str:
    return (
        "return {\n"
        f'    ["client_id"] = "{lua_escape(client_id)}",\n'
        f'    ["client_secret"] = "{lua_escape(client_secret)}",\n'
        f'    ["access_token"] = "{lua_escape(access_token)}",\n'
        f'    ["refresh_token"] = "{lua_escape(refresh_token)}",\n'
        f'    ["expires_at"] = {int(expires_at)},\n'
        "}\n"
    )


def exchange_code(client_id: str, client_secret: str, code: str, redirect_uri: str) -> dict:
    payload = urllib.parse.urlencode({
        "code": code,
        "redirect_uri": redirect_uri,
        "client_id": client_id,
        "client_secret": client_secret,
        "scope": "read write",
        "grant_type": "authorization_code",
    }).encode("utf-8")

    req = urllib.request.Request(
        TOKEN_URL,
        data=payload,
        method="POST",
        headers={
            "Content-Type": "application/x-www-form-urlencoded",
            "Accept": "application/json",
            "User-Agent": "QuickRSS-KOReader-Auth/1.0",
        },
    )
    try:
        with urllib.request.urlopen(req, timeout=20) as resp:
            body = resp.read().decode("utf-8")
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"Token exchange failed (HTTP {exc.code}): {detail}") from exc

    data = json.loads(body)
    if "access_token" not in data or "refresh_token" not in data:
        raise RuntimeError(f"Unexpected token response from Inoreader: {data}")
    return data


def make_handler(expected_state: str, result: dict):
    class CallbackHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self):  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            if parsed.path != "/callback":
                self.send_response(404)
                self.end_headers()
                return

            params = urllib.parse.parse_qs(parsed.query)
            error = params.get("error", [None])[0]
            state = params.get("state", [None])[0]
            code = params.get("code", [None])[0]

            if error:
                result["error"] = params.get("error_description", [error])[0]
                html_body = f"<h2>Authorization failed</h2><p>{html.escape(error)}</p>"
                status = 400
            elif not state or not secrets.compare_digest(state, expected_state):
                result["error"] = "CSRF state mismatch. Please retry."
                html_body = "<h2>Authorization failed</h2><p>Invalid state parameter.</p>"
                status = 400
            elif not code:
                result["error"] = "Missing authorization code in callback."
                html_body = "<h2>Authorization failed</h2><p>Missing code parameter.</p>"
                status = 400
            else:
                result["code"] = code
                html_body = (
                    "<h2>QuickRSS authorized!</h2>"
                    "<p>You can close this browser tab and return to your terminal.</p>"
                )
                status = 200

            body = f"<!doctype html><html><body>{html_body}</body></html>".encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "text/html; charset=utf-8")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, format, *args):  # noqa: A002
            return

    return CallbackHandler


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Authorize QuickRSS with Inoreader (OAuth 2.0) and write inoreader.lua."
    )
    parser.add_argument("--client-id", help="Inoreader App ID (prompted if omitted)")
    parser.add_argument("--client-secret", help="Inoreader App Key (prompted securely if omitted)")
    parser.add_argument("--port", type=int, default=DEFAULT_PORT,
                        help=f"Local callback port (default: {DEFAULT_PORT})")
    parser.add_argument("--output", default=DEFAULT_OUTPUT,
                        help=f"Output Lua file path (default: {DEFAULT_OUTPUT})")
    parser.add_argument("--no-browser", action="store_true",
                        help="Only print the authorization URL instead of opening a browser")
    args = parser.parse_args()

    client_id = (args.client_id or input("Inoreader App ID (client_id): ")).strip()
    if not client_id:
        print("Error: App ID is required.", file=sys.stderr)
        return 1

    client_secret = (args.client_secret or getpass.getpass("Inoreader App Key (client_secret): ")).strip()
    if not client_secret:
        print("Error: App Key is required.", file=sys.stderr)
        return 1

    redirect_uri = f"http://127.0.0.1:{args.port}/callback"
    state = secrets.token_urlsafe(16)
    query = urllib.parse.urlencode({
        "client_id": client_id,
        "redirect_uri": redirect_uri,
        "response_type": "code",
        "scope": "read write",
        "state": state,
    })
    auth_url = f"{AUTH_URL}?{query}"

    result: dict = {}
    server = http.server.HTTPServer(("127.0.0.1", args.port), make_handler(state, result))
    server.timeout = 180

    print("\nAuthorize QuickRSS using this URL:")
    print(f"  {auth_url}\n")
    print(f"Make sure your Inoreader app redirect URI is set to:\n  {redirect_uri}\n")

    if not args.no_browser:
        try:
            webbrowser.open(auth_url)
        except Exception:
            pass

    print("Waiting for OAuth callback (up to 180s)...")
    deadline = time.monotonic() + 180
    while "code" not in result and "error" not in result:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            result["error"] = "Timed out waiting for OAuth callback."
            break
        server.timeout = remaining
        server.handle_request()
    server.server_close()

    if "error" in result:
        print(f"Error: {result['error']}", file=sys.stderr)
        return 1

    print("Exchanging authorization code for tokens...")
    token_data = exchange_code(client_id, client_secret, result["code"], redirect_uri)

    expires_in = int(token_data.get("expires_in") or 86400)
    expires_at = int(time.time()) + expires_in

    lua_content = format_lua_settings(
        client_id=client_id,
        client_secret=client_secret,
        access_token=token_data["access_token"],
        refresh_token=token_data["refresh_token"],
        expires_at=expires_at,
    )

    out_path = os.path.abspath(args.output)
    out_dir = os.path.dirname(out_path)
    if out_dir:
        os.makedirs(out_dir, exist_ok=True)

    flags = os.O_WRONLY | os.O_CREAT | os.O_TRUNC
    fd = os.open(out_path, flags, 0o600)
    try:
        os.write(fd, lua_content.encode("utf-8"))
    finally:
        os.close(fd)
    try:
        os.chmod(out_path, 0o600)
    except OSError:
        pass

    print(f"\nSaved credentials to: {out_path} (permissions 600)")
    print("\nNext steps:")
    print("  1. Copy this file to your Kobo at: .adds/koreader/quickrss/inoreader.lua")
    print("     (or <KOReader data dir>/quickrss/inoreader.lua)")
    print("  2. In QuickRSS: Menu -> Settings -> Feed source -> Inoreader")
    print("  3. Do NOT commit inoreader.lua to git (it contains your private tokens).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
