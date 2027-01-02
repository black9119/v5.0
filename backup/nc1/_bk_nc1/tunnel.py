"""把本地端口转发到设备 127.0.0.1（走 SSH 通道），用于 frida-server 27042。"""
import socket
import threading
import sys
import paramiko

UDID = None
HOST = "127.0.0.1"
SSH_PORT = int(__import__("os").environ.get("XR_PORT", "2222"))
USER = "mobile"
PASS = "black963147"

LOCAL = int(sys.argv[1]) if len(sys.argv) > 1 else 27043
REMOTE_PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 27042


def handle(chan, cli):
    def pump(src, dst):
        try:
            while True:
                d = src.recv(65536)
                if not d:
                    break
                dst.sendall(d)
        except Exception:
            pass
        finally:
            try:
                dst.shutdown(socket.SHUT_WR)
            except Exception:
                pass

    t = threading.Thread(target=pump, args=(cli, chan), daemon=True)
    t.start()
    pump(chan, cli)
    chan.close()
    cli.close()


def main():
    cli_ssh = paramiko.SSHClient()
    cli_ssh.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    cli_ssh.connect(HOST, SSH_PORT, USER, PASS, timeout=15)
    tr = cli_ssh.get_transport()
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("127.0.0.1", LOCAL))
    srv.listen(16)
    print("tunnel 127.0.0.1:%d -> device:%d" % (LOCAL, REMOTE_PORT), flush=True)
    while True:
        c, _ = srv.accept()
        try:
            ch = tr.open_channel("direct-tcpip", ("127.0.0.1", REMOTE_PORT), c.getpeername())
        except Exception as e:
            c.close()
            continue
        threading.Thread(target=handle, args=(ch, c), daemon=True).start()


if __name__ == "__main__":
    main()
