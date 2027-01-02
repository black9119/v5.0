#!/usr/bin/env python3
"""生成《演示系统操作说明书（A 端 / B 端）》Word 文档。"""
from docx import Document
from docx.enum.table import WD_TABLE_ALIGNMENT
from docx.enum.text import WD_ALIGN_PARAGRAPH
from docx.oxml import OxmlElement
from docx.oxml.ns import qn
from docx.shared import Cm, Pt, RGBColor

SHOTS = "/home/user/ab5/test/out_shots"
OUT = "/home/user/Doubao/chats/38462731366750210/演示系统操作说明书-A端与B端.docx"

doc = Document()

# ---------- 页面 ----------
sec = doc.sections[0]
sec.page_width = Cm(21.0)
sec.page_height = Cm(29.7)
for side in ("left_margin", "right_margin", "top_margin", "bottom_margin"):
    setattr(sec, side, Cm(2.5))


def font_of(run, size, bold=False, cn="宋体", en="Times New Roman", color=(0, 0, 0)):
    run.font.size = Pt(size)
    run.font.bold = bold
    run.font.name = en
    run.font.color.rgb = RGBColor(*color)
    rpr = run._element.get_or_add_rPr()
    rfonts = rpr.find(qn("w:rFonts"))
    if rfonts is None:
        rfonts = OxmlElement("w:rFonts")
        rpr.append(rfonts)
    rfonts.set(qn("w:ascii"), en)
    rfonts.set(qn("w:hAnsi"), en)
    rfonts.set(qn("w:eastAsia"), cn)


def body(text, indent=True, size=12, space_after=0):
    p = doc.add_paragraph()
    pf = p.paragraph_format
    pf.line_spacing = 1.5
    pf.space_before = Pt(0)
    pf.space_after = Pt(space_after)
    if indent:
        pf.first_line_indent = Pt(size * 2)
    p.alignment = WD_ALIGN_PARAGRAPH.JUSTIFY
    font_of(p.add_run(text), size)
    return p


def heading(text, level):
    p = doc.add_paragraph(style="Heading %d" % level)
    pf = p.paragraph_format
    pf.keep_with_next = True
    if level == 1:
        pf.space_before = Pt(14)
        pf.space_after = Pt(6)
        size = 16
    else:
        pf.space_before = Pt(11)
        pf.space_after = Pt(5)
        size = 14
    p.alignment = WD_ALIGN_PARAGRAPH.LEFT
    font_of(p.add_run(text), size, bold=True, cn="黑体")
    return p


def caption(text):
    p = doc.add_paragraph()
    pf = p.paragraph_format
    pf.alignment = WD_ALIGN_PARAGRAPH.CENTER
    pf.space_before = Pt(4)
    pf.space_after = Pt(6)
    pf.line_spacing = 1.0
    font_of(p.add_run(text), 10.5)
    return p


def picture(path, width_cm, cap):
    p = doc.add_paragraph()
    p.alignment = WD_ALIGN_PARAGRAPH.CENTER
    p.paragraph_format.space_before = Pt(6)
    p.paragraph_format.space_after = Pt(0)
    p.paragraph_format.keep_with_next = True
    p.add_run().add_picture(path, width=Cm(width_cm))
    caption(cap)


def table_caption(text):
    p = doc.add_paragraph()
    pf = p.paragraph_format
    pf.alignment = WD_ALIGN_PARAGRAPH.CENTER
    pf.space_before = Pt(8)
    pf.space_after = Pt(4)
    pf.keep_with_next = True
    font_of(p.add_run(text), 10.5)
    return p


def shade(cell, hex_color):
    tcpr = cell._tc.get_or_add_tcPr()
    shd = OxmlElement("w:shd")
    shd.set(qn("w:val"), "clear")
    shd.set(qn("w:color"), "auto")
    shd.set(qn("w:fill"), hex_color)
    tcpr.append(shd)


def make_table(rows, widths, header=True):
    t = doc.add_table(rows=len(rows), cols=len(rows[0]))
    t.style = "Table Grid"
    t.alignment = WD_TABLE_ALIGNMENT.CENTER
    t.autofit = False
    for r, row in enumerate(rows):
        tr = t.rows[r]
        trpr = tr._tr.get_or_add_trPr()
        cant = OxmlElement("w:cantSplit")
        trpr.append(cant)
        if r == 0 and header:
            hdr = OxmlElement("w:tblHeader")
            trpr.append(hdr)
        for c, val in enumerate(row):
            cell = tr.cells[c]
            cell.width = Cm(widths[c])
            shade(cell, "F2F2F2") if (r == 0 and header) else None
            para = cell.paragraphs[0]
            pf = para.paragraph_format
            pf.first_line_indent = Pt(0)
            pf.left_indent = Pt(0)
            pf.space_before = Pt(2)
            pf.space_after = Pt(2)
            pf.line_spacing = 1.0
            if r == 0 or c == 0:
                para.alignment = WD_ALIGN_PARAGRAPH.CENTER
            elif len(val) <= 12:
                para.alignment = WD_ALIGN_PARAGRAPH.CENTER
            else:
                para.alignment = WD_ALIGN_PARAGRAPH.LEFT
            font_of(para.add_run(val), 10.5, bold=(r == 0))
    return t


# ---------- 标题 ----------
p = doc.add_paragraph(style="Title")
p.alignment = WD_ALIGN_PARAGRAPH.CENTER
p.paragraph_format.space_after = Pt(18)
font_of(p.add_run("演示系统操作说明书"), 18, bold=True, cn="黑体")

p = doc.add_paragraph(style="Subtitle")
p.alignment = WD_ALIGN_PARAGRAPH.CENTER
p.paragraph_format.space_after = Pt(12)
font_of(p.add_run("A 端 iPhone XR 与 B 端 iPhone 6 Plus ｜ 适用版本 5.0.23+24（ab-bugfix-1）"), 12, cn="楷体")

# ---------- 1 ----------
heading("1 系统构成", 1)
body("这套演示用系统自带的「电话」App 完成全部界面：拨号盘、通话界面、通话计时和通话记录都由系统提供，A 端不出现任何自绘的拨号盘或第二套通话界面。真正的声音不走运营商网络，而是两台手机之间的语音链路，因此不会产生话费，也不会在运营商侧留下记录。")
body("A 端是 iPhone XR，负责拨号、发起通话和显示系统通话界面；B 端是 iPhone 6 Plus，用自己的 App 控制面板接听、静音，并在需要时向 A 端播放忙音、关机等提示音。两台手机需要在同一处、相距一到两米以内。")

picture(f"{SHOTS}/two_phone_layout.png", 14.0, "图1  系统构成：A 端出界面，B 端出接听与指令面板，语音走两台手机之间")

# ---------- 2 ----------
heading("2 开演前的准备", 1)
heading("2.1 A 端（iPhone XR，iOS 18.1.1）", 2)
body("确认设备已越狱（Dopamine，rootless），桌面能找到系统「电话」App。演示包的显示名同样是「电话」，包名 com.example.iosVoiceCall，版本 5.0.23，构建标记 ab-bugfix-1。")
body("确认通话记录清洗守护在运行：它负责把每一通伪造通话的接听状态写成「已接听」，最近通话里不会出现红色未接或已取消。守护挂掉时表现为记录又变红，处理办法见第 6 节。")
heading("2.2 B 端（iPhone 6 Plus，iOS 12.5.7）", 2)
body("安装同一个演示包，桌面图标同样是「电话」。打开后直接进入「B 端（控制）」面板，不需要登录，也不需要额外设置。两台手机的 Wi-Fi 与蓝牙都保持打开，手机之间不要隔墙。")
heading("2.3 连接自检", 2)
body("当前版本的连接状态写在 App 容器的 Documents/rbp2p.log 里：出现 CONNECTED peers=1 表示两台已经连上，出现 schedule reconnect 表示链路断过、正在自动重连。界面上暂时没有指示灯，指示灯会在 7.0 版本加上。")

# ---------- 3 ----------
heading("3 A 端操作步骤", 1)
body("整个 A 端操作就是打一通普通电话，区别在于接通后说话声走自家链路。")

body("第一步，在桌面点「电话」，进入拨号键盘，如图2所示。", indent=False)
picture(f"{SHOTS}/A_dialer.png", 7.2, "图2  A 端拨号盘（5.0.23 界面实测渲染）")

body("第二步，输入要演示的号码。10086、10010 这类特服号码会走「仅展示」分支：A 端本地播放对应的特服语音，B 端只显示号码和归属地，不响铃。普通手机号走正常呼出流程。", indent=False)
body("第三步，点绿色拨号键。屏幕切到系统通话界面，界面元素与真实通话完全一致，如图3所示。", indent=False)
picture(f"{SHOTS}/in_call_schematic.png", 7.2, "图3  系统通话界面（示意）：免提按钮在右上，点亮即外放")

body("第四步，通话中按需使用六个按钮：静音、键盘、免提、添加通话、FaceTime、通讯录。红色圆形按钮结束通话。这些按钮全部由系统绘制，A 端没有替换。", indent=False)
body("第五步，点红色按钮挂断，界面回到系统通话记录页。", indent=False)
body("第六步，进入「最近通话」核对，如图4所示：最新一条应当显示号码、时间，没有红色未接标记。", indent=False)
picture(f"{SHOTS}/A_recents.png", 7.2, "图4  A 端最近通话：记录为已接听，无红色未接标记")

# ---------- 4 ----------
heading("4 B 端操作步骤", 1)
body("B 端全程在自家 App 内操作，界面即控制面板，如图5所示。")
picture(f"{SHOTS}/B_idle.png", 7.2, "图5  B 端（控制）面板：等待来电")

body("开演前可以先在「变声与指令面板」里选端侧音色和降噪档位，选一次即可，后续来电沿用它。面板下方是静音与五种提示音按钮，最底部是绿色接听与红色挂断。", indent=False)
body("A 端拨出后，B 端顶部会显示来电号码与归属地，状态变成「来电中…」，如图6所示。此时点绿色按钮接听，两端开始通话，计时从 00:00 起。", indent=False)
picture(f"{SHOTS}/B_incoming.png", 7.2, "图6  B 端来电中：显示号码、归属地与接听/挂断键")

body("通话中点红色按钮挂断，B 端回到「等待来电」。面板各按钮作用见表1。", indent=False)

table_caption("表1  B 端按钮作用")
make_table([
    ["按钮", "作用", "使用场景"],
    ["静音", "把 B 端麦克风静音，A 端听不到 B 端", "演示中途需要安静时"],
    ["播放忙音", "让 A 端听到忙音", "演示对方正在通话"],
    ["播放关机", "让 A 端听到关机提示", "演示对方已关机"],
    ["播放正忙", "让 A 端听到正忙提示", "演示线路占用"],
    ["播放无法接通", "让 A 端听到无法接通提示", "演示信号不可达"],
    ["播放空号", "让 A 端听到空号提示", "演示号码不存在"],
    ["绿色接听键", "接听来电并开始通话", "来电时"],
    ["红色挂断键", "结束当前通话", "通话中或响铃中"],
], [3.2, 7.4, 5.4])

# ---------- 5 ----------
heading("5 结束与复位", 1)
body("正常挂断后，A 端回到系统通话记录，B 端回到「等待来电」，两台不必重启即可接着演示下一通。连续演示多通时，每通之间留两三秒，让链路状态稳定下来。")
body("如果 A 端停在「通话结束」或「呼叫失败」页面不退出，先在 B 端挂断一次；仍然不退时，从多任务界面上划关掉电话 App 再重新打开，通话记录不受影响。")

# ---------- 6 ----------
heading("6 常见问题", 1)
table_caption("表2  常见现象与处理")
make_table([
    ["现象", "常见原因", "处理"],
    ["B 端听不到 A 端", "两台手机链路断开或距离过远", "把两台手机靠近到一米内，等十几秒让它自动重连"],
    ["A 端听不到 B 端", "B 端麦克风被静音，或 B 端在后台被系统挂起", "取消静音，重新打开 B 端 App"],
    ["最近通话又出现红色未接", "通话记录清洗守护没有运行", "重启守护，或重新安装演示包后再打一通"],
    ["通话界面卡在结束页", "上一通在收尾阶段被打断", "B 端先挂断；仍不退则关掉电话 App 重开"],
    ["B 端一直显示「等待来电」", "A 端没有拨出，或两端没有连上", "先按 2.3 查看日志里是否有 CONNECTED"],
], [4.6, 5.6, 5.8])

# ---------- 7 ----------
heading("7 当前版本的已知限制", 1)
body("以下四条是这一版还没做完的部分，演示时需要避开或提前说明。")
body("免提按钮会自动点亮。通话界面右上角的免提会在通话开始时呈高亮状态，这是系统通话服务自己读到的音频会话状态，A 端 App 改不动，本版暂未修正。")
body("手点免提能否真正外放还未在真机确认。外放由自家语音链路切扬声器实现，不依赖系统通话音频通道，这一条需要在两台真机上实测后才能对外承诺。")
body("还不是完全脱离电脑。A 端让系统电话 App 显示一通「正在通话」，目前仍由电脑侧把注入脚本挂到系统通话服务上，电脑断开后新拨的号码不会进入系统通话界面；已经接通的这一通不受影响。")
body("两台手机的直连语音还在验证中。点对点链路（两台手机直接传音频，不经过任何服务器）的代码已经打进 5.0.23，两台真机的连通与关网条件下的可用性尚未验证，验证通过前演示仍走原有房间链路。")

doc.save(OUT)
print(OUT)
