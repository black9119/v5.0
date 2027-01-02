"""XR 设备操作助手：跑脚本文件、传文件、取文件。

用法:
  python dev.py script <本地脚本.sh>   # 上传到 /var/tmp/_x.sh 并用 sh 执行
  python dev.py put <本地> <设备路径>
  python dev.py get <设备路径> <本地>
  python dev.py sudo <本地脚本.sh>
  python dev.py cmd <单条命令>
"""
import os
import sys

import paramiko

HOST = "127.0.0.1"
PORT = int(os.environ.get("XR_PORT", "2222"))
USER = "mobile"
PWD = "black963147"
SUDO = "black963147"


def client():
    c = paramiko.SSHClient()
    c.set_missing_host_key_policy(paramiko.AutoAddPolicy())
    c.connect(HOST, port=PORT, username=USER, password=PWD, timeout=20,
              allow_agent=False, look_for_keys=False)
    return c


def exec_cmd(c, cmd, timeout=1800):
    stdin, stdout, stderr = c.exec_command(cmd, timeout=timeout)
    out = stdout.read().decode("utf-8", "replace")
    err = stderr.read().decode("utf-8", "replace")
    return stdout.channel.recv_exit_status(), out, err


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 1
    op = sys.argv[1]
    c = client()
    sftp = c.open_sftp()
    try:
        if op == "script":
            local = sys.argv[2]
            sftp.put(local, "/var/tmp/_x.sh")
            code, out, err = exec_cmd(c, "sh /var/tmp/_x.sh")
        elif op == "sudo":
            local = sys.argv[2]
            sftp.put(local, "/var/tmp/_x.sh")
            code, out, err = exec_cmd(
                c, "echo %s | sudo -S sh /var/tmp/_x.sh 2>&1" % SUDO)
        elif op == "put":
            sftp.put(sys.argv[2], sys.argv[3])
            code, out, err = 0, "uploaded %s" % sys.argv[3], ""
        elif op == "get":
            sftp.get(sys.argv[2], sys.argv[3])
            code, out, err = 0, "downloaded %s" % sys.argv[3], ""
        elif op == "push":
            # 直接流式写（大文件走 SFTP 更快）
            sftp.put(sys.argv[2], sys.argv[3], confirm=True)
            code, out, err = 0, "pushed %s" % sys.argv[3], ""
        elif op == "cmd":
            code, out, err = exec_cmd(c, sys.argv[2])
        else:
            print("unknown op", op)
            return 2
        print("[exit %s]" % code)
        if out.strip():
            print(out)
        if err.strip():
            print("ERR:", err)
        return 0
    finally:
        sftp.close()
        c.close()


if __name__ == "__main__":
    sys.exit(main())
