import os, tarfile, zipfile, shutil, sys

tar_path = r"ipa\signed_app.tar"
work = r"ipa\build"
out_ipa = r"ipa\Runner-5.0.23-signed.ipa"

if os.path.isdir(work):
    shutil.rmtree(work)
os.makedirs(work)

with tarfile.open(tar_path) as tf:
    tf.extractall(work)
print("extracted:", os.listdir(work))

payload = os.path.join(work, "Payload")
os.makedirs(payload, exist_ok=True)
app_src = os.path.join(work, "Runner.app")
shutil.move(app_src, os.path.join(payload, "Runner.app"))

if os.path.exists(out_ipa):
    os.remove(out_ipa)

with zipfile.ZipFile(out_ipa, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
    for root, dirs, files in os.walk(payload):
        for f in files:
            full = os.path.join(root, f)
            rel = os.path.relpath(full, work)
            # 保持符号链接为链接（zip 里按文件处理，Flutter 里一般没有关键链接）
            z.write(full, rel)

print("ipa:", out_ipa, os.path.getsize(out_ipa))
