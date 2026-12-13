import importlib.util
import pathlib
import socket
import struct
import threading
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("dev_socks5", ROOT / "tests" / "dev-socks5.py")
dev_socks5 = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(dev_socks5)


class TestDevSocks5(unittest.TestCase):
    def _start_echo_half_close_server(self):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        srv.listen(8)
        port = srv.getsockname()[1]

        def run():
            try:
                conn, _ = srv.accept()
                with conn:
                    chunks = []
                    while True:
                        buf = conn.recv(4096)
                        if not buf:
                            break
                        chunks.append(buf)
                    # Delay slightly after client FIN to verify true half-close survival
                    time.sleep(0.03)
                    conn.sendall(b"REPLY:" + b"".join(chunks))
                    conn.shutdown(socket.SHUT_WR)
            except OSError:
                pass
            finally:
                srv.close()

        t = threading.Thread(target=run, daemon=True)
        t.start()
        return port, t

    def _start_proxy(self, username="", password=""):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind(("127.0.0.1", 0))
        srv.listen(8)
        port = srv.getsockname()[1]

        def run():
            try:
                client, _ = srv.accept()
                dev_socks5.handle_client(client, "", username, password)
            except OSError:
                pass
            finally:
                srv.close()

        t = threading.Thread(target=run, daemon=True)
        t.start()
        return port, t

    def test_rfc1929_auth_and_half_close(self):
        echo_port, echo_t = self._start_echo_half_close_server()
        proxy_port, proxy_t = self._start_proxy("alice", "s3cr3t")

        with socket.create_connection(("127.0.0.1", proxy_port), timeout=5) as s:
            s.sendall(b"\x05\x01\x02")
            self.assertEqual(dev_socks5.recv_exact(s, 2), b"\x05\x02")
            s.sendall(b"\x01\x05alice\x06s3cr3t")
            self.assertEqual(dev_socks5.recv_exact(s, 2), b"\x01\x00")
            s.sendall(b"\x05\x01\x00\x01" + socket.inet_aton("127.0.0.1") + struct.pack("!H", echo_port))
            dev_socks5.recv_reply(s)

            s.sendall(b"half-close-payload")
            s.shutdown(socket.SHUT_WR)

            resp = bytearray()
            while True:
                chunk = s.recv(4096)
                if not chunk:
                    break
                resp.extend(chunk)
            self.assertEqual(bytes(resp), b"REPLY:half-close-payload")

        echo_t.join(timeout=3)
        proxy_t.join(timeout=3)

    def test_rfc1929_rejects_bad_password(self):
        proxy_port, proxy_t = self._start_proxy("alice", "s3cr3t")
        with socket.create_connection(("127.0.0.1", proxy_port), timeout=5) as s:
            s.sendall(b"\x05\x01\x02")
            self.assertEqual(dev_socks5.recv_exact(s, 2), b"\x05\x02")
            s.sendall(b"\x01\x05alice\x05wrong")
            self.assertEqual(dev_socks5.recv_exact(s, 2), b"\x01\x01")
        proxy_t.join(timeout=3)


if __name__ == "__main__":
    unittest.main()
