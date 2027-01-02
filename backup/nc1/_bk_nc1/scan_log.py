import re, sys
path = r"C:\Users\Administrator\AppData\Local\Temp\sl2.txt"
keys = ("iosVoiceCall", "Runner.app", "26DC5953")
neg = ("BackgroundShortcutRunner", "CDMServiceGraphRunner", "SBDynamicFlashlight")
pat = re.compile("|".join(["exec", "spawn", "launch", "sign", "deny", "invalid", "kill", "crash", "Sandbox", "exited", "boot", "Boot"]), re.I)
n = 0
with open(path, "r", encoding="utf-8", errors="replace") as f:
    for line in f:
        if any(k in line for k in neg):
            continue
        if not any(k in line for k in keys):
            continue
        if not pat.search(line):
            continue
        print(line.rstrip()[:400])
        n += 1
        if n > 80:
            break
print("---matched", n)
