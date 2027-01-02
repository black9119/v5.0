"""XR 设备命令行（走 pymobiledevice3 的 2222->22 转发 + SSH）。"""
import sys
import paramiko

HOST = "127.0.0.1"
PORT = int(__import__("os").environ.get("XR_PORT", "2222"))
USER = "mobile"
PWD = "black963147"


def connect():
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect(HOST, port=PORT, username=USER, password=PWD, timeout=15,
              allow_agent=False, look_for_keys=False)
    return c


def run(c, cmd, timeout=120):
    stdin, stdout, stderr = c.exec_command(cmd, timeout=timeout)
    out = stdout.read().decode("utf-8", "replace")
    err = stderr.read().decode("utf-8", "replace")
    code = stdout.channel.recv_exit_status()
    return code, out, err


def sudo(c, cmd, timeout=180):
    return run(c, "echo %s | sudo -S sh -c %s" % (PWD, repr(cmd).replace("'", '"')), timeout)


if __name__ == "__main__":
    c = connect()
    for cmd in sys.argv[1:]:
        code, out, err = run(c, cmd)
        print("$ %s\n[exit %s] %s%s" % (cmd, code, out, ("ERR:" + err) if err.strip() else ""))
    c.close()
