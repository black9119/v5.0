import re, sys
path = sys.argv[1] if len(sys.argv) > 1 else r"C:\Users\Administrator\AppData\Local\Temp\sl5.txt"
keys = ("iosVoiceCall", "26DC5953")
noise = ("SplashBoard", "Snapshot", "appstored", "symptomsd", "locationd", "bluetoothd", "useractivityd")
pat = re.compile("|".join(["exit", "terminat", "denied", "not allowed", "invalid", "crash", "signal", "kill", "abort", "dyld", "Library not loaded", "reason", "spawn"]), re.I)
n = 0
for line in open(path, encoding="utf-8", errors="replace"):
    if not any(k in line for k in keys):
        continue
    if any(k in line for k in noise):
        continue
    if not pat.search(line):
        continue
    print(line.rstrip()[:400])
    n += 1
    if n > 60:
        break
print("matched", n)
