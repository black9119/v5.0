import sys, threading, time, json
import frida

PORT = int(sys.argv[1]) if len(sys.argv) > 1 else 27043
TARGET = sys.argv[2] if len(sys.argv) > 2 else "SpringBoard"
SCRIPT = sys.argv[3] if len(sys.argv) > 3 else r"js\lock.js"

dev = frida.get_device_manager().add_remote_device("127.0.0.1:%d" % PORT)

if TARGET.isdigit():
    pid = int(TARGET)
    print("按 pid attach", pid)
else:
    procs = dev.enumerate_processes()
    print("进程数:", len(procs))
    hits = [p for p in procs if p.name == TARGET]
    if not hits:
        hits = [p for p in procs if TARGET.lower() in p.name.lower()]
    print("匹配:", [(p.pid, p.name) for p in hits][:10])
    if not hits:
        print("没找到目标进程，列出前 20:", [(p.pid, p.name) for p in procs[:20]])
        sys.exit(1)
    pid = hits[0].pid
    print("attach", pid, hits[0].name)

done = threading.Event()
result = {}


def on_message(msg, data):
    print("MSG:", json.dumps(msg, ensure_ascii=False)[:2000])
    result["msg"] = msg
    done.set()


session = dev.attach(pid)
script = session.create_script(open(SCRIPT, encoding="utf-8").read())
script.on("message", on_message)
script.load()
if done.wait(8):
    print("OK")
else:
    print("超时没有回调")
