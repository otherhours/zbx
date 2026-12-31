#!/usr/bin/env python3
"""Zero-dependency allowlisted egress proxy & secret-injecting HTTPS gateway for zbx.

Runs inside the locked-down zbx-proxy-<name> sidecar container using Python 3.10+
stdlib only.

Listeners:
  - 0.0.0.0:8080 (proxy): HTTP & HTTPS CONNECT allowlisting proxy.
    * CONNECT tunnels TCP blindly (end-to-end TLS intact; NO MITM CA injection).
    * Plain HTTP requests are allowlist-checked and NEVER receive SECRET_HEADERS.
  - 0.0.0.0:8081 (gateway): Proxy-terminated HTTPS secret-injecting gateway.
    * Accepts http://zbx-proxy-<name>:8081/<host>/<path> over the internal network.
    * Requires <host> to be in BOTH ALLOW_HOSTS and SECRET_HEADERS (exact match).
    * Strips client-supplied copies of declared secret headers (case-insensitive),
      injects the real credential headers in-memory, and forwards upstream over
      verified TLS (ssl.create_default_context()).

Security invariants:
  - Config JSON is read once on startup and IMMEDIATELY unlinked before binding.
  - Resolved upstream IPs are checked before connecting (blocking loopback,
    link-local, cloud metadata 169.254.169.254 / fd00:ec2::254, IPv6 ::1 /
    fe80::/10, unspecified, multicast, and IPv4-mapped IPv6 equivalents), and
    connections are opened directly to the validated IP to prevent DNS rebinding.
  - Structured JSONL egress logs never record headers, query strings, bodies,
    or secret values.
"""

from __future__ import annotations

import argparse
import datetime
import http.client
import http.server
import ipaddress
import json
import os
import re
import select
import signal
import socket
import ssl
import sys
import threading
import urllib.parse
from typing import Any

EXACT_HOST_RE = re.compile(
    r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)*$"
)
WILDCARD_HOST_RE = re.compile(
    r"^\*\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"
)
HEADER_NAME_RE = re.compile(r"^[A-Za-z0-9-]+$")

FORBIDDEN_SECRET_HEADERS = frozenset(
    {
        "host",
        "connection",
        "content-length",
        "transfer-encoding",
        "proxy-authorization",
        "proxy-connection",
        "upgrade",
        "te",
        "keep-alive",
        "trailer",
    }
)

HOP_BY_HOP_HEADERS = frozenset(
    {
        "connection",
        "keep-alive",
        "proxy-authenticate",
        "proxy-authorization",
        "proxy-connection",
        "te",
        "trailer",
        "transfer-encoding",
        "upgrade",
    }
)

AWS_IPV6_IMDS = ipaddress.ip_address("fd00:ec2::254")
CGNAT_NET = ipaddress.IPv4Network("100.64.0.0/10")
THIS_NET_V4 = ipaddress.IPv4Network("0.0.0.0/8")
NAT64_WELL_KNOWN = ipaddress.IPv6Network("64:ff9b::/96")
NAT64_LOCAL = ipaddress.IPv6Network("64:ff9b:1::/48")
DEFAULT_ALLOWED_PORTS = frozenset({80, 443})
DEFAULT_PLACEHOLDER = "zbx-proxy-placeholder"
CLIENT_TIMEOUT = 30.0
UPSTREAM_TIMEOUT = 60.0
TUNNEL_IDLE_TIMEOUT = 300.0
MAX_REQUEST_BODY_BYTES = 16 * 1024 * 1024  # 16 MiB safety cap for 256 MiB sidecar
MAX_LOG_BYTES = 4 * 1024 * 1024  # Rotate at 4 MiB (<= 8 MiB total in 16 MiB tmpfs)
MAX_TRAILER_LINES = 64
MAX_CONCURRENT_REQUESTS = 64
ASCII_DIGITS_RE = re.compile(r"^[0-9]+$")
CHUNK_SIZE_RE = re.compile(rb"^[0-9A-Fa-f]{1,16}$")


def _has_numeric_final_label(host: str) -> bool:
    """Return True for raw IPv4 literals or all-numeric final labels like *.0.1."""
    return host.rsplit(".", 1)[-1].isdigit()


def normalize_host(raw: str) -> str | None:
    """Normalize a request hostname; return lowercase host or None if invalid."""
    if not isinstance(raw, str) or not raw or len(raw) > 254:
        return None
    for ch in raw:
        code = ord(ch)
        if code <= 0x20 or code >= 0x7F:
            return None
    # Reject schemes, userinfo, paths, ports, wildcards, brackets, query/fragment
    if any(c in raw for c in "@/\\:*?#[]"):
        return None
    host = raw[:-1] if raw.endswith(".") else raw
    if not host or len(host) > 253:
        return None
    host = host.lower()
    if not EXACT_HOST_RE.match(host):
        return None
    if _has_numeric_final_label(host):
        return None
    return host


def validate_allow_pattern(raw: str) -> str:
    """Validate an ALLOW_HOSTS entry (exact hostname or *.domain.tld)."""
    if not isinstance(raw, str) or not raw or len(raw) > 253:
        raise ValueError(f"invalid allow_hosts entry: {raw!r}")
    for ch in raw:
        code = ord(ch)
        if code <= 0x20 or code >= 0x7F:
            raise ValueError(f"invalid control/whitespace in allow_hosts entry: {raw!r}")
    low = raw.lower()
    if low.startswith("*."):
        if not WILDCARD_HOST_RE.match(low) or _has_numeric_final_label(low[2:]):
            raise ValueError(f"invalid wildcard allow_hosts entry: {raw!r}")
        return low
    if not EXACT_HOST_RE.match(low) or _has_numeric_final_label(low):
        raise ValueError(f"invalid exact allow_hosts entry: {raw!r}")
    return low


class HostAllowlist:
    """Strict exact and *.domain host allowlist matcher."""

    def __init__(self, patterns: list[str]) -> None:
        self.exact: set[str] = set()
        self.wildcard_suffixes: tuple[str, ...] = ()
        suffixes: list[str] = []
        for pat in patterns:
            norm = validate_allow_pattern(pat)
            if norm.startswith("*."):
                # Keep leading '.' to enforce a literal label boundary
                suffixes.append(norm[1:])
            else:
                self.exact.add(norm)
        self.wildcard_suffixes = tuple(sorted(set(suffixes)))

    def matches(self, raw_host: str) -> bool:
        norm = normalize_host(raw_host)
        if norm is None:
            return False
        if norm in self.exact:
            return True
        for suffix in self.wildcard_suffixes:
            if norm.endswith(suffix) and len(norm) > len(suffix):
                return True
        return False


def _is_blocked_ip_obj(
    ip: ipaddress.IPv4Address | ipaddress.IPv6Address,
    allow_loopback: bool = False,
) -> bool:
    """Default-deny all non-global IPs (including RFC1918, CGNAT, ULA, and transition prefixes)."""
    if isinstance(ip, ipaddress.IPv6Address):
        # Recursively check IPv4-embedded IPv6 transition prefixes.
        if ip.ipv4_mapped is not None:
            return _is_blocked_ip_obj(ip.ipv4_mapped, allow_loopback=allow_loopback)
        if ip.sixtofour is not None:
            return _is_blocked_ip_obj(ip.sixtofour, allow_loopback=allow_loopback)
        if ip.teredo is not None:
            srv_ip, cli_ip = ip.teredo
            return _is_blocked_ip_obj(srv_ip, allow_loopback=allow_loopback) or _is_blocked_ip_obj(
                cli_ip, allow_loopback=allow_loopback
            )
        if ip in NAT64_WELL_KNOWN or ip in NAT64_LOCAL:
            embedded_v4 = ipaddress.IPv4Address(int(ip) & 0xFFFFFFFF)
            return _is_blocked_ip_obj(embedded_v4, allow_loopback=allow_loopback)
        if ip == AWS_IPV6_IMDS:
            return True

    if ip.is_loopback:
        return not allow_loopback

    if isinstance(ip, ipaddress.IPv4Address):
        if ip in CGNAT_NET or ip in THIS_NET_V4:
            return True

    if (
        ip.is_private
        or ip.is_link_local
        or ip.is_unspecified
        or ip.is_multicast
        or ip.is_reserved
        or not ip.is_global
    ):
        return True
    return False


def is_blocked_ip(ip_str: str, allow_loopback: bool = False) -> bool:
    """Return True if an upstream IP should be blocked for SSRF/metadata safety."""
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return True
    return _is_blocked_ip_obj(ip, allow_loopback=allow_loopback)


class BlockedUpstreamIPError(Exception):
    """Raised when DNS resolution yields a forbidden upstream IP address."""


def resolve_and_connect_tcp(
    host: str,
    port: int,
    allow_loopback: bool = False,
    timeout: float = UPSTREAM_TIMEOUT,
) -> socket.socket:
    """Resolve host once, reject any forbidden IP, and connect directly to the IP."""
    infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
    if not infos:
        raise OSError(f"no addresses resolved for {host}")

    # Validate ALL resolved addresses before attempting any connection so
    # dual-record / DNS-rebinding responses cannot slip past SSRF checks.
    safe_infos: list[tuple[Any, ...]] = []
    for info in infos:
        family, socktype, proto, _, sockaddr = info
        ip_str = sockaddr[0]
        if is_blocked_ip(ip_str, allow_loopback=allow_loopback):
            raise BlockedUpstreamIPError(f"resolved IP {ip_str} is blocked")
        safe_infos.append((family, socktype, proto, sockaddr))

    last_err: OSError | None = None
    for family, socktype, proto, sockaddr in safe_infos:
        sock: socket.socket | None = None
        try:
            sock = socket.socket(family, socktype, proto)
            sock.settimeout(timeout)
            sock.connect(sockaddr)
            return sock
        except OSError as exc:
            last_err = exc
            if sock is not None:
                try:
                    sock.close()
                except OSError:
                    pass
    if last_err is not None:
        raise last_err
    raise OSError(f"failed to connect to {host}:{port}")


class PinnedHTTPConnection(http.client.HTTPConnection):
    """HTTPConnection that connects via SSRF-checked resolved IP (no re-resolve)."""

    def __init__(
        self,
        host: str,
        port: int,
        allow_loopback: bool = False,
        timeout: float = UPSTREAM_TIMEOUT,
    ) -> None:
        super().__init__(host, port=port, timeout=timeout)
        self._allow_loopback = allow_loopback

    def connect(self) -> None:
        self.sock = resolve_and_connect_tcp(
            self.host,
            self.port,
            allow_loopback=self._allow_loopback,
            timeout=self.timeout or UPSTREAM_TIMEOUT,
        )


class PinnedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection with SSRF-checked IP + verified TLS SNI & hostname check."""

    def __init__(
        self,
        host: str,
        port: int,
        server_hostname: str,
        context: ssl.SSLContext,
        allow_loopback: bool = False,
        timeout: float = UPSTREAM_TIMEOUT,
    ) -> None:
        super().__init__(host, port=port, timeout=timeout, context=context)
        self._server_hostname = server_hostname
        self._allow_loopback = allow_loopback

    def connect(self) -> None:
        raw_sock = resolve_and_connect_tcp(
            self.host,
            self.port,
            allow_loopback=self._allow_loopback,
            timeout=self.timeout or UPSTREAM_TIMEOUT,
        )
        try:
            self.sock = self._context.wrap_socket(
                raw_sock, server_hostname=self._server_hostname
            )
        except Exception:
            try:
                raw_sock.close()
            except OSError:
                pass
            raise


class EgressLogger:
    """Thread-safe structured JSONL logger (mode 0644, never logs secrets)."""

    def __init__(self, path: str) -> None:
        self.path = path
        self._lock = threading.Lock()
        self._ensure_file()

    def _ensure_file(self) -> None:
        parent = os.path.dirname(self.path)
        if parent:
            os.makedirs(parent, exist_ok=True)
        fd = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
        os.close(fd)
        try:
            os.chmod(self.path, 0o644)
        except OSError:
            pass

    def log(
        self,
        *,
        action: str,
        listener: str,
        method: str,
        host: str,
        port: int,
        reason: str,
    ) -> None:
        ts = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        safe_method = "".join(c for c in str(method)[:32] if 0x20 <= ord(c) < 0x7F)
        safe_host = "".join(c for c in str(host)[:256] if 0x20 <= ord(c) < 0x7F)
        safe_reason = "".join(c for c in str(reason)[:256] if 0x20 <= ord(c) < 0x7F)
        entry = {
            "ts": ts,
            "action": action,
            "listener": listener,
            "method": safe_method,
            "host": safe_host,
            "port": int(port),
            "reason": safe_reason,
        }
        line = json.dumps(entry, separators=(",", ":")) + "\n"
        payload = line.encode("utf-8")
        with self._lock:
            try:
                try:
                    st = os.stat(self.path)
                    if st.st_size + len(payload) > MAX_LOG_BYTES:
                        os.replace(self.path, f"{self.path}.1")
                except FileNotFoundError:
                    pass
                fd = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
                try:
                    os.write(fd, payload)
                finally:
                    os.close(fd)
            except OSError:
                # Never allow log write errors (e.g. ENOSPC) to fail or crash proxying.
                pass


class ProxyConfig:
    """In-memory validated proxy configuration."""

    def __init__(
        self,
        *,
        allowlist: HostAllowlist,
        secret_headers: dict[str, list[tuple[str, str]]],
        placeholder: str,
        log_path: str,
        listen_host: str,
        proxy_port: int,
        gateway_port: int,
        allowed_ports: frozenset[int],
        allow_loopback_upstream: bool,
        insecure_test_upstream_http: bool,
        test_upstream_overrides: dict[str, dict[str, Any]],
    ) -> None:
        self.allowlist = allowlist
        self.secret_headers = secret_headers
        self.placeholder = placeholder
        self.log_path = log_path
        self.listen_host = listen_host
        self.proxy_port = proxy_port
        self.gateway_port = gateway_port
        self.allowed_ports = allowed_ports
        self.allow_loopback_upstream = allow_loopback_upstream
        self.insecure_test_upstream_http = insecure_test_upstream_http
        self.test_upstream_overrides = test_upstream_overrides
        self.ssl_context = ssl.create_default_context()
        self.ssl_context.check_hostname = True
        self.ssl_context.verify_mode = ssl.CERT_REQUIRED


def load_and_unlink_config(
    config_path: str,
    *,
    allow_loopback_upstream: bool = False,
    insecure_test_upstream_http: bool = False,
) -> ProxyConfig:
    """Read config JSON into memory and immediately unlink the file."""
    if insecure_test_upstream_http and not allow_loopback_upstream:
        raise ValueError(
            "--insecure-test-upstream-http requires --allow-loopback-upstream (test-only)"
        )

    raw_bytes: bytes
    try:
        with open(config_path, "rb") as fh:
            raw_bytes = fh.read()
    finally:
        # Always remove secret-bearing config file immediately, even on error.
        try:
            os.unlink(config_path)
        except FileNotFoundError:
            pass

    if os.path.exists(config_path):
        raise RuntimeError(f"failed to unlink config file: {config_path}")

    data = json.loads(raw_bytes.decode("utf-8"))
    if not isinstance(data, dict):
        raise ValueError("config JSON must be an object")

    raw_allow = data.get("allow_hosts", [])
    if not isinstance(raw_allow, list) or not all(isinstance(x, str) for x in raw_allow):
        raise ValueError("allow_hosts must be a list of hostnames")
    allowlist = HostAllowlist(raw_allow)

    raw_secrets = data.get("secret_headers", {})
    if not isinstance(raw_secrets, dict):
        raise ValueError("secret_headers must be an object mapping host -> rules")

    secret_headers: dict[str, list[tuple[str, str]]] = {}
    for host_key, rules in raw_secrets.items():
        if not isinstance(host_key, str) or "*" in host_key:
            raise ValueError(f"secret_headers host must be an exact hostname: {host_key!r}")
        norm_host = normalize_host(host_key)
        if norm_host is None or norm_host != host_key.lower():
            raise ValueError(f"invalid secret_headers host: {host_key!r}")
        if not allowlist.matches(norm_host):
            raise ValueError(
                f"secret_headers host '{norm_host}' is not allowed by allow_hosts"
            )
        if not isinstance(rules, list):
            raise ValueError(f"secret_headers[{host_key!r}] must be a list")

        parsed_rules: list[tuple[str, str]] = []
        seen_headers: set[str] = set()
        for item in rules:
            if not isinstance(item, dict):
                raise ValueError(f"invalid secret rule for {norm_host}")
            hname = item.get("header")
            hval = item.get("value")
            if not isinstance(hname, str) or not HEADER_NAME_RE.match(hname):
                raise ValueError(f"invalid secret header name: {hname!r}")
            if hname.lower() in FORBIDDEN_SECRET_HEADERS:
                raise ValueError(f"forbidden secret header name: {hname!r}")
            if hname.lower() in seen_headers:
                raise ValueError(f"duplicate secret header '{hname}' for host '{norm_host}'")
            if not isinstance(hval, str) or not hval:
                raise ValueError(f"empty secret header value for {norm_host}:{hname}")
            if "\r" in hval or "\n" in hval:
                raise ValueError(f"CR/LF not permitted in secret header value for {norm_host}:{hname}")
            seen_headers.add(hname.lower())
            parsed_rules.append((hname, hval))
        if parsed_rules:
            secret_headers[norm_host] = parsed_rules

    placeholder = data.get("placeholder", DEFAULT_PLACEHOLDER)
    if not isinstance(placeholder, str) or not placeholder:
        placeholder = DEFAULT_PLACEHOLDER

    log_path = data.get("log_path", "/run/zbx/egress.log")
    if not isinstance(log_path, str) or not log_path:
        raise ValueError("invalid log_path")

    listen_host = data.get("listen_host", "0.0.0.0")
    proxy_port = int(data.get("proxy_port", 8080))
    gateway_port = int(data.get("gateway_port", 8081))

    raw_ports = data.get("allowed_connect_ports")
    if raw_ports is None:
        allowed_ports = DEFAULT_ALLOWED_PORTS
    else:
        if not isinstance(raw_ports, list):
            raise ValueError("allowed_connect_ports must be a list of integers")
        ports_set: set[int] = set()
        for p in raw_ports:
            pi = int(p)
            if not (1 <= pi <= 65535):
                raise ValueError(f"invalid allowed port: {p!r}")
            ports_set.add(pi)
        allowed_ports = frozenset(ports_set)

    # Test-only upstream overrides are strictly ignored unless BOTH test CLI flags are set.
    test_overrides: dict[str, dict[str, Any]] = {}
    if allow_loopback_upstream and insecure_test_upstream_http:
        raw_ov = data.get("test_upstream_overrides", {})
        if isinstance(raw_ov, dict):
            for k, v in raw_ov.items():
                nh = normalize_host(k)
                if nh and isinstance(v, dict):
                    test_overrides[nh] = v

    return ProxyConfig(
        allowlist=allowlist,
        secret_headers=secret_headers,
        placeholder=placeholder,
        log_path=log_path,
        listen_host=listen_host,
        proxy_port=proxy_port,
        gateway_port=gateway_port,
        allowed_ports=allowed_ports,
        allow_loopback_upstream=allow_loopback_upstream,
        insecure_test_upstream_http=insecure_test_upstream_http,
        test_upstream_overrides=test_overrides,
    )


def _connection_header_tokens(headers: http.client.HTTPMessage) -> set[str]:
    """Return lowercased header names nominated as hop-by-hop via Connection header."""
    tokens: set[str] = set()
    for val in headers.get_all("Connection") or []:
        for part in val.split(","):
            tok = part.strip().lower()
            if tok:
                tokens.add(tok)
    return tokens


def _read_exact(rfile: Any, length: int) -> bytes:
    """Read exactly `length` bytes from rfile (safe for both buffered and raw streams)."""
    buf = bytearray()
    while len(buf) < length:
        chunk = rfile.read(length - len(buf))
        if not chunk:
            raise ValueError("truncated request body")
        buf.extend(chunk)
    return bytes(buf)


def _read_chunked_body(rfile: Any, max_bytes: int = MAX_REQUEST_BODY_BYTES) -> bytes:
    """Decode an HTTP/1.1 Transfer-Encoding: chunked request body."""
    chunks: list[bytes] = []
    total = 0
    while True:
        size_line = rfile.readline(65536)
        if not size_line or not size_line.endswith(b"\n"):
            raise ValueError("invalid or truncated chunk size line")
        size_str = size_line.split(b";", 1)[0].strip()
        if not CHUNK_SIZE_RE.match(size_str):
            raise ValueError("invalid chunk size")
        chunk_size = int(size_str, 16)
        if chunk_size == 0:
            # Consume trailer headers until empty line (strictly bounded)
            trailer_count = 0
            while True:
                trailer = rfile.readline(65536)
                if trailer in (b"\r\n", b"\n", b""):
                    break
                if not trailer.endswith(b"\n"):
                    raise ValueError("overlong chunk trailer")
                trailer_count += 1
                if trailer_count > MAX_TRAILER_LINES:
                    raise ValueError("too many chunk trailer headers")
            break
        total += chunk_size
        if total > max_bytes:
            raise ValueError("request body exceeds maximum allowed size")
        data = _read_exact(rfile, chunk_size)
        crlf = _read_exact(rfile, 2)
        if crlf != b"\r\n":
            raise ValueError("missing CRLF after chunk")
        chunks.append(data)
    return b"".join(chunks)


def _read_request_body(handler: http.server.BaseHTTPRequestHandler) -> bytes | None:
    """Read request body cleanly while rejecting CL+TE request smuggling."""
    cl_vals = handler.headers.get_all("Content-Length")
    te_vals = handler.headers.get_all("Transfer-Encoding")
    if cl_vals and te_vals:
        raise ValueError("ambiguous Content-Length and Transfer-Encoding headers")

    # Satisfy Expect: 100-continue before attempting to read client body so curl
    # and HTTP/1.1 clients do not stall waiting for 100 Continue.
    expect_vals = handler.headers.get_all("Expect") or []
    for ev in expect_vals:
        if ev.strip().lower() == "100-continue":
            if handler.request_version == "HTTP/1.1":
                handler.wfile.write(b"HTTP/1.1 100 Continue\r\n\r\n")
                handler.wfile.flush()
            break

    if te_vals:
        tokens = [
            tok.strip().lower()
            for raw_te in te_vals
            for tok in raw_te.split(",")
            if tok.strip()
        ]
        if tokens == ["chunked"]:
            return _read_chunked_body(handler.rfile)
        raise ValueError("unsupported Transfer-Encoding")
    if cl_vals:
        if len(cl_vals) > 1:
            raise ValueError("multiple Content-Length headers")
        raw_cl = cl_vals[0].strip()
        if not ASCII_DIGITS_RE.match(raw_cl):
            raise ValueError("invalid Content-Length")
        length = int(raw_cl, 10)
        if length < 0 or length > MAX_REQUEST_BODY_BYTES:
            raise ValueError("Content-Length out of range")
        if length == 0:
            return b""
        return _read_exact(handler.rfile, length)
    return None


def _collect_forward_headers(
    headers: http.client.HTTPMessage,
    skip_headers: set[str] | frozenset[str],
) -> list[tuple[str, str]]:
    """Validate client headers and preserve duplicates as an ordered list."""
    out: list[tuple[str, str]] = []
    for k, v in headers.items():
        if not HEADER_NAME_RE.match(k):
            raise ValueError("invalid request header name")
        if "\r" in v or "\n" in v:
            raise ValueError("invalid request header value")
        if k.lower() in skip_headers:
            continue
        out.append((k, v))
    return out


def _send_upstream_request(
    conn: http.client.HTTPConnection,
    method: str,
    path: str,
    headers_list: list[tuple[str, str]],
    body: bytes | None,
) -> http.client.HTTPResponse:
    """Send upstream request preserving multi-value headers (e.g. Cookie)."""
    conn.putrequest(method, path, skip_host=True, skip_accept_encoding=True)
    for k, v in headers_list:
        conn.putheader(k, v)
    conn.endheaders(body)
    return conn.getresponse()


def _send_plain_response(
    handler: http.server.BaseHTTPRequestHandler,
    status: int,
    reason: str,
    body_text: str,
) -> None:
    body = body_text.encode("utf-8")
    handler.send_response(status, reason)
    handler.send_header("Content-Type", "text/plain; charset=utf-8")
    handler.send_header("Content-Length", str(len(body)))
    handler.send_header("Connection", "close")
    handler.end_headers()
    if handler.command != "HEAD":
        handler.wfile.write(body)
    handler.wfile.flush()
    handler.close_connection = True


def _relay_upstream_response(
    handler: http.server.BaseHTTPRequestHandler,
    resp: http.client.HTTPResponse,
) -> None:
    """Relay upstream HTTP status, headers, and streaming/fixed body to client."""
    resp_conn_tokens = _connection_header_tokens(resp.headers)
    skip_headers = set(HOP_BY_HOP_HEADERS | resp_conn_tokens)

    content_length = resp.getheader("Content-Length")
    no_body = (
        handler.command == "HEAD"
        or (100 <= resp.status < 200)
        or resp.status in (204, 304)
    )
    is_http10 = handler.request_version == "HTTP/1.0"
    use_chunked = (not no_body) and (not is_http10) and (bool(resp.chunked) or content_length is None)
    if use_chunked or resp.chunked:
        skip_headers.add("content-length")

    handler.send_response(resp.status, resp.reason)
    for k, v in resp.headers.items():
        if k.lower() in skip_headers:
            continue
        handler.send_header(k, v)
    if use_chunked:
        handler.send_header("Transfer-Encoding", "chunked")
    handler.send_header("Connection", "close")
    handler.end_headers()
    handler.close_connection = True

    if no_body:
        handler.wfile.flush()
        return

    if use_chunked:
        while True:
            chunk = resp.read1(16384) if hasattr(resp, "read1") else resp.read(16384)
            if not chunk:
                break
            handler.wfile.write(f"{len(chunk):x}\r\n".encode("ascii"))
            handler.wfile.write(chunk)
            handler.wfile.write(b"\r\n")
            handler.wfile.flush()
        handler.wfile.write(b"0\r\n\r\n")
        handler.wfile.flush()
    else:
        while True:
            chunk = resp.read(16384)
            if not chunk:
                break
            handler.wfile.write(chunk)
            handler.wfile.flush()


def _tunnel_bidirectional(client_sock: socket.socket, upstream_sock: socket.socket) -> None:
    """Blindly relay TCP bytes between client and upstream until EOF or idle timeout."""
    sockets = [client_sock, upstream_sock]
    client_sock.setblocking(False)
    upstream_sock.setblocking(False)
    try:
        while sockets:
            readable, _, exceptional = select.select(
                sockets, [], sockets, TUNNEL_IDLE_TIMEOUT
            )
            if exceptional or not readable:
                break
            for src in readable:
                dst = upstream_sock if src is client_sock else client_sock
                try:
                    data = src.recv(65536)
                except BlockingIOError:
                    continue
                except OSError:
                    return
                if not data:
                    try:
                        dst.shutdown(socket.SHUT_WR)
                    except OSError:
                        pass
                    sockets.remove(src)
                    continue
                view = memoryview(data)
                sent = 0
                while sent < len(view):
                    _, writable, err = select.select([], [dst], [dst], UPSTREAM_TIMEOUT)
                    if err or not writable:
                        return
                    try:
                        n = dst.send(view[sent:])
                    except BlockingIOError:
                        continue
                    except OSError:
                        return
                    if n == 0:
                        return
                    sent += n
    finally:
        for s in (upstream_sock,):
            try:
                s.close()
            except OSError:
                pass


class ThreadingHTTPServer(http.server.ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = True

    def __init__(
        self,
        server_address: tuple[str, int],
        RequestHandlerClass: type[http.server.BaseHTTPRequestHandler],
        proxy_config: ProxyConfig,
        egress_logger: EgressLogger,
    ) -> None:
        self.proxy_config = proxy_config
        self.egress_logger = egress_logger
        self._conn_sem = threading.BoundedSemaphore(MAX_CONCURRENT_REQUESTS)
        super().__init__(server_address, RequestHandlerClass)

    def process_request(self, request: Any, client_address: Any) -> None:
        if not self._conn_sem.acquire(blocking=False):
            try:
                request.sendall(
                    b"HTTP/1.1 503 Service Unavailable\r\n"
                    b"Content-Type: text/plain; charset=utf-8\r\n"
                    b"Content-Length: 26\r\n"
                    b"Connection: close\r\n\r\n"
                    b"Too many open connections\n"
                )
            except OSError:
                pass
            self.shutdown_request(request)
            return
        try:
            super().process_request(request, client_address)
        except Exception:
            self._conn_sem.release()
            raise

    def process_request_thread(self, request: Any, client_address: Any) -> None:
        try:
            super().process_request_thread(request, client_address)
        finally:
            self._conn_sem.release()


class BaseEgressHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    timeout = CLIENT_TIMEOUT
    server: ThreadingHTTPServer

    def log_message(self, format: str, *args: Any) -> None:
        # Suppress default stderr logging to avoid leaking request URLs/queries.
        return

    def send_error(
        self,
        code: int,
        message: str | None = None,
        explain: str | None = None,
    ) -> None:
        _send_plain_response(self, code, message or "Error", f"{code} {message or 'Error'}\n")


class AllowlistProxyHandler(BaseEgressHandler):
    """Listener 1 (port 8080): HTTP and HTTPS CONNECT allowlisting proxy."""

    # Unbuffered rfile guarantees CONNECT never over-reads pipelined TLS ClientHello bytes.
    rbufsize = 0

    def do_CONNECT(self) -> None:
        cfg = self.server.proxy_config
        logger = self.server.egress_logger

        target = self.path.strip()
        if ":" not in target or target.count(":") != 1:
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=target,
                port=0,
                reason="invalid CONNECT target",
            )
            _send_plain_response(self, 400, "Bad Request", "Invalid CONNECT host:port\n")
            return

        raw_host, raw_port = target.split(":", 1)
        if ASCII_DIGITS_RE.match(raw_port):
            port = int(raw_port, 10)
        else:
            port = -1

        norm_host = normalize_host(raw_host)
        if norm_host is None:
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=raw_host,
                port=max(port, 0),
                reason="invalid host",
            )
            _send_plain_response(self, 403, "Forbidden", "Blocked by zbx egress proxy: invalid host\n")
            return

        if not (1 <= port <= 65535):
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=norm_host,
                port=0,
                reason="invalid port",
            )
            _send_plain_response(self, 400, "Bad Request", "Invalid port\n")
            return

        if not cfg.allowlist.matches(norm_host):
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=norm_host,
                port=port,
                reason="host not in ALLOW_HOSTS",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: host '{norm_host}' is not in ALLOW_HOSTS\n",
            )
            return

        if port not in cfg.allowed_ports:
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=norm_host,
                port=port,
                reason="port not allowed",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: port {port} is not allowed\n",
            )
            return

        try:
            upstream_sock = resolve_and_connect_tcp(
                norm_host,
                port,
                allow_loopback=cfg.allow_loopback_upstream,
            )
        except BlockedUpstreamIPError:
            logger.log(
                action="blocked",
                listener="proxy",
                method="CONNECT",
                host=norm_host,
                port=port,
                reason="blocked upstream IP",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: resolved upstream IP for '{norm_host}' is forbidden\n",
            )
            return
        except OSError as exc:
            _send_plain_response(self, 502, "Bad Gateway", f"Upstream connection failed: {exc}\n")
            return

        try:
            logger.log(
                action="allowed",
                listener="proxy",
                method="CONNECT",
                host=norm_host,
                port=port,
                reason="allowed",
            )
            self.wfile.write(
                b"HTTP/1.1 200 Connection Established\r\n"
                b"Proxy-Agent: zbx-egress-proxy\r\n\r\n"
            )
            self.wfile.flush()
        except Exception:
            try:
                upstream_sock.close()
            except OSError:
                pass
            raise
        self.close_connection = True
        _tunnel_bidirectional(self.connection, upstream_sock)

    def _handle_plain_http(self) -> None:
        cfg = self.server.proxy_config
        logger = self.server.egress_logger

        parsed = urllib.parse.urlsplit(self.path)
        if parsed.scheme.lower() != "http" or not parsed.hostname:
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=parsed.hostname or self.path[:128],
                port=80,
                reason="invalid HTTP proxy URL",
            )
            _send_plain_response(
                self,
                400,
                "Bad Request",
                "Plain proxy requests must use absolute http:// URLs\n",
            )
            return

        if parsed.username is not None or parsed.password is not None:
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=parsed.hostname,
                port=80,
                reason="userinfo not permitted in proxy URL",
            )
            _send_plain_response(self, 400, "Bad Request", "Userinfo not permitted in URL\n")
            return

        try:
            port = parsed.port if parsed.port is not None else 80
        except ValueError:
            _send_plain_response(self, 400, "Bad Request", "Invalid port in URL\n")
            return

        norm_host = normalize_host(parsed.hostname)
        if norm_host is None:
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=parsed.hostname,
                port=port,
                reason="invalid host",
            )
            _send_plain_response(self, 403, "Forbidden", "Blocked by zbx egress proxy: invalid host\n")
            return

        if not cfg.allowlist.matches(norm_host):
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=norm_host,
                port=port,
                reason="host not in ALLOW_HOSTS",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: host '{norm_host}' is not in ALLOW_HOSTS\n",
            )
            return

        if port not in cfg.allowed_ports:
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=norm_host,
                port=port,
                reason="port not allowed",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: port {port} is not allowed\n",
            )
            return

        try:
            body = _read_request_body(self)
        except ValueError as exc:
            _send_plain_response(self, 400, "Bad Request", f"{exc}\n")
            return

        upstream_path = parsed.path or "/"
        if parsed.query:
            upstream_path = f"{upstream_path}?{parsed.query}"

        conn_tokens = _connection_header_tokens(self.headers)
        skip_headers = HOP_BY_HOP_HEADERS | conn_tokens | {"host", "content-length", "expect"}

        # Never inject SECRET_HEADERS over cleartext HTTP on Listener 1.
        host_header = norm_host if port == 80 else f"{norm_host}:{port}"
        try:
            client_headers = _collect_forward_headers(self.headers, skip_headers)
        except ValueError as exc:
            _send_plain_response(self, 400, "Bad Request", f"{exc}\n")
            return

        fwd_headers: list[tuple[str, str]] = [("Host", host_header)]
        fwd_headers.extend(client_headers)
        if body is not None:
            fwd_headers.append(("Content-Length", str(len(body))))
        fwd_headers.append(("Connection", "close"))

        conn = PinnedHTTPConnection(
            norm_host,
            port=port,
            allow_loopback=cfg.allow_loopback_upstream,
        )
        try:
            resp = _send_upstream_request(conn, self.command, upstream_path, fwd_headers, body)
            logger.log(
                action="allowed",
                listener="proxy",
                method=self.command,
                host=norm_host,
                port=port,
                reason="allowed",
            )
            _relay_upstream_response(self, resp)
        except BlockedUpstreamIPError:
            logger.log(
                action="blocked",
                listener="proxy",
                method=self.command,
                host=norm_host,
                port=port,
                reason="blocked upstream IP",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx egress proxy: resolved upstream IP for '{norm_host}' is forbidden\n",
            )
        except (OSError, http.client.HTTPException) as exc:
            _send_plain_response(self, 502, "Bad Gateway", f"Upstream request failed: {exc}\n")
        finally:
            conn.close()

    def do_GET(self) -> None:
        self._handle_plain_http()

    def do_POST(self) -> None:
        self._handle_plain_http()

    def do_PUT(self) -> None:
        self._handle_plain_http()

    def do_PATCH(self) -> None:
        self._handle_plain_http()

    def do_DELETE(self) -> None:
        self._handle_plain_http()

    def do_HEAD(self) -> None:
        self._handle_plain_http()

    def do_OPTIONS(self) -> None:
        self._handle_plain_http()


class SecretGatewayHandler(BaseEgressHandler):
    """Listener 2 (port 8081): Proxy-terminated HTTPS secret-injecting gateway."""

    def do_CONNECT(self) -> None:
        _send_plain_response(
            self,
            405,
            "Method Not Allowed",
            "CONNECT is not allowed on secret gateway (use http://zbx-proxy-<name>:8081/<host>/<path>)\n",
        )

    def _parse_gateway_target(self, raw_target: str) -> tuple[str, str] | None:
        """Extract (raw_host, upstream_path_and_query) from /<host>/<path>[?query]."""
        if not raw_target.startswith("/") or raw_target.startswith("//"):
            return None
        if "?" in raw_target:
            path_part, query_part = raw_target.split("?", 1)
        else:
            path_part, query_part = raw_target, ""
        # Reject CR/LF or other control chars in path/query
        for ch in raw_target:
            code = ord(ch)
            if code < 0x20 or code == 0x7F:
                return None
        remainder = path_part[1:]
        if not remainder:
            return None
        if "/" in remainder:
            raw_host, rest = remainder.split("/", 1)
            upstream_path = "/" + rest
        else:
            raw_host = remainder
            upstream_path = "/"
        if not raw_host:
            return None
        if query_part:
            upstream_path = f"{upstream_path}?{query_part}"
        return raw_host, upstream_path

    def _handle_gateway(self) -> None:
        cfg = self.server.proxy_config
        logger = self.server.egress_logger

        parsed = self._parse_gateway_target(self.path)
        if parsed is None:
            logger.log(
                action="blocked",
                listener="gateway",
                method=self.command,
                host=self.path[:128],
                port=443,
                reason="invalid gateway path (expected /<host>/<path>)",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                "Blocked by zbx secret gateway: expected /<host>/<path>\n",
            )
            return

        raw_host, upstream_path = parsed
        norm_host = normalize_host(raw_host)
        if norm_host is None:
            logger.log(
                action="blocked",
                listener="gateway",
                method=self.command,
                host=raw_host,
                port=443,
                reason="invalid host",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                "Blocked by zbx secret gateway: invalid host\n",
            )
            return

        if not cfg.allowlist.matches(norm_host):
            logger.log(
                action="blocked",
                listener="gateway",
                method=self.command,
                host=norm_host,
                port=443,
                reason="host not in ALLOW_HOSTS",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx secret gateway: host '{norm_host}' is not in ALLOW_HOSTS\n",
            )
            return

        secret_rules = cfg.secret_headers.get(norm_host)
        if not secret_rules:
            logger.log(
                action="blocked",
                listener="gateway",
                method=self.command,
                host=norm_host,
                port=443,
                reason="host not in SECRET_HEADERS",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx secret gateway: host '{norm_host}' has no SECRET_HEADERS rule\n",
            )
            return

        try:
            body = _read_request_body(self)
        except ValueError as exc:
            _send_plain_response(self, 400, "Bad Request", f"{exc}\n")
            return

        # Strip hop-by-hop headers AND any client-supplied copies of declared secret headers.
        secret_names_lower = {h.lower() for h, _ in secret_rules}
        conn_tokens = _connection_header_tokens(self.headers)
        skip_headers = HOP_BY_HOP_HEADERS | conn_tokens | secret_names_lower | {
            "host",
            "content-length",
            "expect",
        }

        try:
            client_headers = _collect_forward_headers(self.headers, skip_headers)
        except ValueError as exc:
            _send_plain_response(self, 400, "Bad Request", f"{exc}\n")
            return

        fwd_headers: list[tuple[str, str]] = [("Host", norm_host)]
        fwd_headers.extend(client_headers)

        # Inject the real credential headers on the proxy side only.
        for hname, hval in secret_rules:
            fwd_headers.append((hname, hval))

        if body is not None:
            fwd_headers.append(("Content-Length", str(len(body))))
        fwd_headers.append(("Connection", "close"))

        # Upstream connection: verified HTTPS on port 443 in production.
        # Test-only override is strictly gated behind BOTH test CLI flags.
        upstream_port = 443
        conn: http.client.HTTPConnection
        override = (
            cfg.test_upstream_overrides.get(norm_host)
            if (cfg.allow_loopback_upstream and cfg.insecure_test_upstream_http)
            else None
        )
        if override is not None:
            ov_host = str(override["host"])
            ov_port = int(override["port"])
            ov_scheme = str(override.get("scheme", "http")).lower()
            upstream_port = ov_port
            if ov_scheme == "https":
                conn = PinnedHTTPSConnection(
                    ov_host,
                    port=ov_port,
                    server_hostname=norm_host,
                    context=cfg.ssl_context,
                    allow_loopback=True,
                )
            else:
                conn = PinnedHTTPConnection(
                    ov_host,
                    port=ov_port,
                    allow_loopback=True,
                )
        else:
            conn = PinnedHTTPSConnection(
                norm_host,
                port=443,
                server_hostname=norm_host,
                context=cfg.ssl_context,
                allow_loopback=cfg.allow_loopback_upstream,
            )

        try:
            resp = _send_upstream_request(conn, self.command, upstream_path, fwd_headers, body)
            logger.log(
                action="allowed",
                listener="gateway",
                method=self.command,
                host=norm_host,
                port=upstream_port,
                reason="allowed",
            )
            _relay_upstream_response(self, resp)
        except BlockedUpstreamIPError:
            logger.log(
                action="blocked",
                listener="gateway",
                method=self.command,
                host=norm_host,
                port=upstream_port,
                reason="blocked upstream IP",
            )
            _send_plain_response(
                self,
                403,
                "Forbidden",
                f"Blocked by zbx secret gateway: resolved upstream IP for '{norm_host}' is forbidden\n",
            )
        except (OSError, ssl.SSLError, http.client.HTTPException) as exc:
            _send_plain_response(self, 502, "Bad Gateway", f"Upstream TLS request failed: {exc}\n")
        finally:
            conn.close()

    def do_GET(self) -> None:
        self._handle_gateway()

    def do_POST(self) -> None:
        self._handle_gateway()

    def do_PUT(self) -> None:
        self._handle_gateway()

    def do_PATCH(self) -> None:
        self._handle_gateway()

    def do_DELETE(self) -> None:
        self._handle_gateway()

    def do_HEAD(self) -> None:
        self._handle_gateway()

    def do_OPTIONS(self) -> None:
        self._handle_gateway()


class EgressProxyServer:
    """Runs both the allowlisting proxy (:8080) and secret gateway (:8081)."""

    def __init__(self, config: ProxyConfig) -> None:
        self.config = config
        self.logger = EgressLogger(config.log_path)
        self.proxy_server = ThreadingHTTPServer(
            (config.listen_host, config.proxy_port),
            AllowlistProxyHandler,
            config,
            self.logger,
        )
        try:
            self.gateway_server = ThreadingHTTPServer(
                (config.listen_host, config.gateway_port),
                SecretGatewayHandler,
                config,
                self.logger,
            )
        except Exception:
            self.proxy_server.server_close()
            raise
        self._threads: list[threading.Thread] = []

    def start_background(self) -> None:
        t1 = threading.Thread(
            target=self.proxy_server.serve_forever,
            kwargs={"poll_interval": 0.2},
            name="zbx-egress-proxy",
            daemon=True,
        )
        t2 = threading.Thread(
            target=self.gateway_server.serve_forever,
            kwargs={"poll_interval": 0.2},
            name="zbx-secret-gateway",
            daemon=True,
        )
        self._threads = [t1, t2]
        t1.start()
        t2.start()

    def shutdown(self) -> None:
        self.proxy_server.shutdown()
        self.gateway_server.shutdown()
        self.proxy_server.server_close()
        self.gateway_server.server_close()
        for t in self._threads:
            t.join(timeout=2.0)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="zbx allowlisted egress proxy & secret-injecting HTTPS gateway"
    )
    parser.add_argument(
        "config_path",
        help="Path to JSON config file (read once and immediately unlinked)",
    )
    parser.add_argument(
        "--allow-loopback-upstream",
        action="store_true",
        default=False,
        help="TEST-ONLY: allow connecting to loopback upstream IPs",
    )
    parser.add_argument(
        "--insecure-test-upstream-http",
        action="store_true",
        default=False,
        help="TEST-ONLY (requires --allow-loopback-upstream): enable test_upstream_overrides",
    )
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    try:
        config = load_and_unlink_config(
            args.config_path,
            allow_loopback_upstream=args.allow_loopback_upstream,
            insecure_test_upstream_http=args.insecure_test_upstream_http,
        )
    except Exception as exc:
        print(f"zbx-egress-proxy: configuration error: {exc}", file=sys.stderr)
        return 1

    server = EgressProxyServer(config)
    stop_event = threading.Event()

    def _handle_signal(_signum: int, _frame: Any) -> None:
        stop_event.set()

    signal.signal(signal.SIGTERM, _handle_signal)
    signal.signal(signal.SIGINT, _handle_signal)

    server.start_background()
    try:
        while not stop_event.is_set():
            stop_event.wait(timeout=1.0)
    finally:
        server.shutdown()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
