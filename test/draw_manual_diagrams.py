#!/usr/bin/env python3
"""画说明书用的两张示意图：系统通话界面、双机点对点结构。"""
from PIL import Image, ImageDraw, ImageFont

CJK = "/usr/share/fonts/opentype/noto/NotoSansCJK-Regular.ttc"
CJK_B = "/usr/share/fonts/opentype/noto/NotoSansCJK-Bold.ttc"


def font(size, bold=False):
    path = CJK_B if bold else CJK
    try:
        return ImageFont.truetype(path, size, index=0)
    except Exception:
        return ImageFont.truetype(CJK, size, index=0)


def center(d, cx, y, text, f, fill):
    w = d.textlength(text, font=f)
    d.text((cx - w / 2, y), text, font=f, fill=fill)


# ---------- 图：系统通话界面（示意） ----------
W, H = 828, 1472
img = Image.new("RGB", (W, H), (24, 24, 26))
d = ImageDraw.Draw(img)
# 顶部渐变
for y in range(420):
    t = y / 420
    c = int(26 + 18 * (1 - t))
    d.line([(0, y), (W, y)], fill=(c, c, c + 2))

cx = W // 2
center(d, cx, 70, "09:41", font(38, True), (255, 255, 255))
center(d, cx, 190, "10086", font(76, True), (255, 255, 255))
center(d, cx, 300, "通话中 00:12", font(38), (170, 170, 175))

white = (246, 246, 246)
grey_fill = (58, 58, 61)
label = (200, 200, 205)

positions = [
    ("静音", 170, 600, "mic"),
    ("键盘", 380, 600, "pad"),
    ("免提", 590, 600, "spk"),
    ("添加通话", 170, 870, "plus"),
    ("FaceTime", 380, 870, "video"),
    ("通讯录", 590, 870, "person"),
]
R = 82


def draw_icon(kind, x, y, color):
    if kind == "mic":
        d.rounded_rectangle([x - 13, y - 34, x + 13, y + 8], radius=13, outline=color, width=6)
        d.arc([x - 28, y - 8, x + 28, y + 34], start=0, end=180, fill=color, width=6)
        d.line([(x, y + 34), (x, y + 50)], fill=color, width=6)
    elif kind == "pad":
        for r in range(3):
            for c in range(3):
                px = x - 30 + c * 30
                py = y - 30 + r * 30
                d.ellipse([px - 6, py - 6, px + 6, py + 6], fill=color)
    elif kind == "spk":
        d.polygon([(x - 34, y - 14), (x - 16, y - 14), (x + 4, y - 34), (x + 4, y + 34),
                   (x - 16, y + 14), (x - 34, y + 14)], fill=color)
        for i, rr in enumerate((26, 44)):
            d.arc([x + 2 - rr, y - rr, x + 2 + rr, y + rr], start=-52, end=52, fill=color, width=6)
    elif kind == "plus":
        d.line([(x - 32, y), (x + 32, y)], fill=color, width=7)
        d.line([(x, y - 32), (x, y + 32)], fill=color, width=7)
    elif kind == "video":
        d.rounded_rectangle([x - 34, y - 20, x + 14, y + 20], radius=8, outline=color, width=6)
        d.polygon([(x + 18, y - 14), (x + 38, y - 26), (x + 38, y + 26), (x + 18, y + 14)], fill=color)
    elif kind == "person":
        d.ellipse([x - 17, y - 32, x + 17, y + 2], outline=color, width=6)
        d.arc([x - 32, y + 2, x + 32, y + 46], start=180, end=360, fill=color, width=6)


for name, x, y, icon in positions:
    on = name == "免提"
    fill = white if on else grey_fill
    ic = (30, 30, 32) if on else white
    d.ellipse([x - R, y - R, x + R, y + R], fill=fill)
    draw_icon(icon, x, y, ic)
    center(d, x, y + R + 16, name, font(34), label)

# 结束通话
ey = 1140
ER = 78
d.ellipse([cx - ER, ey - ER, cx + ER, ey + ER], fill=(255, 59, 48))
d.rounded_rectangle([cx - 34, ey - 9, cx + 34, ey + 9], radius=9, fill=(255, 255, 255))
center(d, cx, ey + ER + 14, "结束通话", font(32), label)

# 标注：箭头指向「免提」
ax, ay = 590 + R + 6, 600
tipx, tipy = W - 150, 470
d.line([(ax, ay), (tipx, tipy + 10)], fill=(255, 149, 0), width=5)
d.polygon([(ax + 2, ay + 2), (ax + 26, ay - 6), (ax + 16, ay + 22)], fill=(255, 149, 0))
d.text((W - 300, 402), "点亮 = 外放", font=font(30, True), fill=(255, 149, 0))
d.text((W - 300, 446), "（扬声器）", font=font(26), fill=(255, 149, 0))
img.save("/home/user/ab5/test/out_shots/in_call_schematic.png")

# ---------- 图：双机点对点结构 ----------
W, H = 1400, 720
img = Image.new("RGB", (W, H), (255, 255, 255))
d = ImageDraw.Draw(img)
d.rounded_rectangle([20, 20, W - 20, H - 20], radius=24, outline=(210, 210, 214), width=3)

fw, fh = 190, 380
ay = (H - fh) // 2
for x, title, sub in ((110, "A端 iPhone XR", "系统电话 App 拨号/通话界面"),):
    d.rounded_rectangle([x, ay, x + fw, ay + fh], radius=26, outline=(60, 60, 67), width=5)
    d.rounded_rectangle([x + 14, ay + 60, x + fw - 14, ay + fh - 60], radius=8, fill=(28, 28, 30))
    center(d, x + fw // 2, ay + fh + 16, title, font(30), (30, 30, 32))
    center(d, x + fw // 2, ay + fh + 60, "iOS 18.1.1", font(26), (120, 120, 125))

bx = W - 110 - fw
d.rounded_rectangle([bx, ay, bx + fw, ay + fh], radius=26, outline=(60, 60, 67), width=5)
d.rounded_rectangle([bx + 14, ay + 60, bx + fw - 14, ay + fh - 60], radius=8, fill=(28, 28, 30))
center(d, bx + fw // 2, ay + fh + 16, "B端 iPhone 6 Plus", font(30), (30, 30, 32))
center(d, bx + fw // 2, ay + fh + 60, "iOS 12.5.7", font(26), (120, 120, 125))

# 中间链路
mid = W // 2
d.ellipse([mid - 130, 190, mid + 130, 450], outline=(0, 122, 255), width=4)
center(d, mid, 250, "点对点音频", font(34, True), (0, 90, 200))
center(d, mid, 310, "两台手机直连", font(28), (80, 80, 90))
center(d, mid, 360, "不经过运营商", font(28), (80, 80, 90))
d.line([(mid - 200, 320), (mid - 140, 320)], fill=(0, 122, 255), width=4)
d.line([(mid + 140, 320), (mid + 200, 320)], fill=(0, 122, 255), width=4)

img.save("/home/user/ab5/test/out_shots/two_phone_layout.png")
print("ok")
