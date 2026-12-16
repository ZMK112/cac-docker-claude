#!/usr/bin/env python3
"""Small local SOCKS5 proxy for Docker-mode fail-closed and half-close tests.

Supports:
- NO AUTHENTICATION REQUIRED (default)
- RFC 1929 USERNAME/PASSWORD authentication (when --username is configured)
- CONNECT (IPv4, IPv6, and domain-name targets)
- Half-close (TCP FIN / SHUT_WR propagation without dropping reverse traffic)
"""

from __future__ import annotations

import argparse
import socket
import struct
import threading
import traceback
from urllib.parse import unquote, urlparse


def recv_exact(sock: socket.socket, size: int) -> bytes:
    data = bytearray()
    while len(data) < size:
        chunk = sock.recv(size - len(data))
        if not chunk:
            raise ConnectionError("unexpected EOF")
        data.extend(chunk)
    return bytes(data)


def _relay_one_way(src: socket.socket, dst: socket.socket) -> None:
    try:
        while True:
            data = src.recv(65536)
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        try:
            dst.shutdown(socket.SHUT_WR)
        except OSError:
            pass


def pump(a: socket.socket, b: socket.socket) -> None:
    try:
        a.settimeout(None)
        b.settimeout(None)
        t1 = threading.Thread(target=_relay_one_way, args=(a, b), daemon=True)
        t2 = threading.Thread(target=_relay_one_way, args=(b, a), daemon=True)
        t1.start()
        t2.start()
        t1.join()
        t2.join()
    finally:
        for sock in (a, b):
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            try:
                sock.close()
            except OSError:
                pass


def read_target(client: socket.socket) -> tuple[str, int]:
    version, cmd, _, atyp = recv_exact(client, 4)
    if version != 5 or cmd != 1:
        raise ValueError("unsupported SOCKS5 request")

    if atyp == 1:
        host = socket.inet_ntoa(recv_exact(client, 4))
    elif atyp == 3:
        length = recv_exact(client, 1)[0]
        host = recv_exact(client, length).decode("utf-8", "replace")
    elif atyp == 4:
        host = socket.inet_ntop(socket.AF_INET6, recv_exact(client, 16))
    else:
        raise ValueError("unsupported address type")

    port = struct.unpack("!H", recv_exact(client, 2))[0]
    return host, port


def recv_reply(sock: socket.socket) -> None:
    version, status, _, atyp = recv_exact(sock, 4)
    if version != 5 or status != 0:
        raise ConnectionError(f"upstream SOCKS5 connect failed: status={status}")
    if atyp == 1:
        recv_exact(sock, 4)
    elif atyp == 3:
        recv_exact(sock, recv_exact(sock, 1)[0])
    elif atyp == 4:
        recv_exact(sock, 16)
    else:
        raise ConnectionError(f"unsupported upstream reply atyp={atyp}")
    recv_exact(sock, 2)


def send_connect_request(sock: socket.socket, host: str, port: int) -> None:
    try:
        packed = socket.inet_aton(host)
        sock.sendall(b"\x05\x01\x00\x01" + packed + struct.pack("!H", port))
        return
    except OSError:
        pass

    try:
        packed = socket.inet_pton(socket.AF_INET6, host)
        sock.sendall(b"\x05\x01\x00\x04" + packed + struct.pack("!H", port))
        return
    except OSError:
        pass

    host_bytes = host.encode("utf-8")
    sock.sendall(b"\x05\x01\x00\x03" + bytes([len(host_bytes)]) + host_bytes + struct.pack("!H", port))


def connect_via_upstream(host: str, port: int, upstream: str) -> socket.socket:
    upstream = upstream.strip()
    if "://" not in upstream:
        upstream = f"socks5://{upstream}"

    parsed = urlparse(upstream)
    if parsed.scheme not in ("socks5", "socks5h"):
        raise ValueError(f"unsupported upstream scheme: {parsed.scheme}")

    upstream_host = parsed.hostname or ""
    upstream_port = parsed.port or 1080
    username = unquote(parsed.username or "")
    password = unquote(parsed.password or "")

    sock = socket.create_connection((upstream_host, upstream_port), timeout=15)
    try:
        if username:
            sock.sendall(b"\x05\x01\x02")
        else:
            sock.sendall(b"\x05\x01\x00")

        version, method = recv_exact(sock, 2)
        if version != 5 or method == 0xFF:
            raise ConnectionError("upstream SOCKS5 auth negotiation failed")

        if method == 0x02:
            user_bytes = username.encode("utf-8")
            pass_bytes = password.encode("utf-8")
            sock.sendall(b"\x01" + bytes([len(user_bytes)]) + user_bytes + bytes([len(pass_bytes)]) + pass_bytes)
            auth_version, auth_status = recv_exact(sock, 2)
            if auth_version != 1 or auth_status != 0:
                raise ConnectionError("upstream SOCKS5 auth rejected")
        elif method != 0x00:
            raise ConnectionError(f"unsupported upstream SOCKS5 auth method: {method}")

        send_connect_request(sock, host, port)
        recv_reply(sock)
        return sock
    except Exception:
        try:
            sock.close()
        except OSError:
            pass
        raise


def handle_client(
    client: socket.socket,
    upstream_proxy: str = "",
    username: str = "",
    password: str = "",
) -> None:
    upstream: socket.socket | None = None
    auth_done = False
    reply_sent = False
    try:
        version, methods_len = recv_exact(client, 2)
        methods = recv_exact(client, methods_len)
        if version != 5:
            client.sendall(b"\x05\xff")
            return
        if username:
            if 2 not in methods:
                client.sendall(b"\x05\xff")
                return
            client.sendall(b"\x05\x02")
            auth_ver, ulen = recv_exact(client, 2)
            req_user = recv_exact(client, ulen).decode("utf-8", "replace")
            plen = recv_exact(client, 1)[0]
            req_pass = recv_exact(client, plen).decode("utf-8", "replace")
            if auth_ver != 1 or req_user != username or req_pass != password:
                client.sendall(b"\x01\x01")
                return
            client.sendall(b"\x01\x00")
        else:
            if 0 not in methods:
                client.sendall(b"\x05\xff")
                return
            client.sendall(b"\x05\x00")
        auth_done = True

        host, port = read_target(client)
        print(f"CONNECT {host}:{port}", flush=True)
        if upstream_proxy:
            upstream = connect_via_upstream(host, port, upstream_proxy)
        else:
            upstream = socket.create_connection((host, port), timeout=15)
        bind_host, bind_port = upstream.getsockname()[:2]
        try:
            reply = b"\x05\x00\x00\x01" + socket.inet_aton(bind_host) + struct.pack("!H", bind_port)
        except OSError:
            # Test helper only: a zero bind address keeps the CONNECT success
            # reply valid even when the host stack picked an IPv6 local socket.
            reply = b"\x05\x00\x00\x01\x00\x00\x00\x00\x00\x00"

        client.sendall(reply)
        reply_sent = True
        upstream.settimeout(None)
        pump(client, upstream)
    except Exception:
        traceback.print_exc()
        if auth_done and not reply_sent:
            try:
                client.sendall(b"\x05\x01\x00\x01\x00\x00\x00\x00\x00\x00")
            except OSError:
                pass
    finally:
        if upstream is not None:
            try:
                upstream.close()
            except OSError:
                pass
        try:
            client.close()
        except OSError:
            pass


def serve(
    host: str,
    port: int,
    upstream_proxy: str = "",
    username: str = "",
    password: str = "",
) -> None:
    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind((host, port))
    server.listen(128)
    print(f"listening on socks5://{host}:{port}", flush=True)
    if upstream_proxy:
        print(f"upstream proxy: {upstream_proxy}", flush=True)
    try:
        while True:
            client, _ = server.accept()
            threading.Thread(
                target=handle_client,
                args=(client, upstream_proxy, username, password),
                daemon=True,
            ).start()
    finally:
        server.close()


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=17890)
    parser.add_argument("--upstream", default="")
    parser.add_argument("--username", default="")
    parser.add_argument("--password", default="")
    args = parser.parse_args()
    serve(args.host, args.port, args.upstream, args.username, args.password)


if __name__ == "__main__":
    main()
