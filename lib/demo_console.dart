import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';

import 'package:rb_voice/rb_voice.dart';

import 'audio_manager.dart';
import 'globals.dart';
import 'pressable.dart';
import 'ui_b_panels.dart';
import 'zego_endpoint_store.dart';
import 'zego_service.dart';

/// 本机控制台（XR 作 A 端时用）。
///
/// 单机架构下没有对端可遥控，所以 B 端那套「变声 + 指令 + ID」面板必须在本机也有一份，
/// 而且逻辑直接打到本机引擎：改音色、调监听音量、放提示音，都是自己身上生效。
/// 面板本身复用 `ui_b_panels.dart`，两端只有一份实现，改一处两端同时变。
class DemoConsole extends StatefulWidget {
  const DemoConsole({super.key});

  @override
  State<DemoConsole> createState() => _DemoConsoleState();
}

class _DemoConsoleState extends State<DemoConsole> {
  static const Color _blue = Color(0xFF007AFF);
  static const Color _grey = Color(0xFF8A8A8E);
  static const Color _card = Color(0xFFF2F2F7);
  static const Color _line = Color(0xFFE5E5EA);

  final ZegoService _zego = ZegoService();

  bool _demoLocal = false;
  bool _fullDuplex = true;
  double _volume = 1.0;
  bool _holding = false;

  @override
  void initState() {
    super.initState();
    _demoLocal = Globals.demoLocal;
    _fullDuplex = Globals.fullDuplex;
    _volume = Globals.monitorVolume;
    ZegoEndpointStore.ensureLoaded();
  }

  void _snack(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(text, style: const TextStyle(fontSize: 13)),
        duration: const Duration(seconds: 2),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  // ---------------- 变声 ----------------

  Future<void> _openVoicePicker() async {
    await showCupertinoModalPopup<void>(
      context: context,
      builder: (BuildContext c) => VoicePickerSheet(
        onPick: (String id) async {
          await Globals.saveVoiceModel(id);
          await Globals.syncAutoVoiceFromManual(id);
          // 通话中立刻生效；不在通话时只落盘，下一通启用
          try {
            await _zego.setVoiceModel(id);
          } catch (_) {}
          if (mounted) setState(() {});
          _snack(id.isEmpty ? '已切回原声' : '音色：${Globals.voiceLabel(id)}');
        },
        onAutoChanged: (bool v) async {
          await Globals.saveAutoVoiceEnabled(v);
          if (mounted) setState(() {});
        },
      ),
    );
  }

  String get _denoiseText => !Globals.denoiseOn
      ? '关'
      : (Globals.denoiseLevel >= 2 ? '强' : '轻');

  Future<void> _toggleDenoise() async {
    bool on;
    int level;
    if (!Globals.denoiseOn) {
      on = true;
      level = 1;
    } else if (Globals.denoiseLevel < 2) {
      on = true;
      level = Globals.denoiseLevel + 1;
    } else {
      on = false;
      level = 2;
    }
    setState(() {
      Globals.denoiseOn = on;
      Globals.denoiseLevel = level;
    });
    await Globals.saveDenoise(on, level);
    try {
      await RbVoice.instance.setDenoise(on: on, level: level);
    } catch (_) {}
    _snack(on ? '降噪：$_denoiseText' : '降噪已关闭');
  }

  // ---------------- 指令（本机直接出声）----------------

  void _command(String action) {
    if (action == 'stop') {
      AudioManager().stop();
      _snack('已停止');
      return;
    }
    AudioManager().playSound(action);
    _snack('播放：${_commandLabel(action)}');
  }

  String _commandLabel(String a) {
    switch (a) {
      case 'busy':
        return '忙音';
      case 'power_off':
        return '已关机';
      case 'in_call':
        return '正忙';
      case 'unreachable':
        return '无法接通';
      case 'empty':
        return '空号';
      default:
        return a;
    }
  }

  // ---------------- 按住说话（半双工门控）----------------

  Future<void> _setHold(bool down) async {
    if (!_demoLocal) {
      _snack('先打开「单机演示」；按住说话只在演示通话里有效');
      return;
    }
    setState(() => _holding = down);
    Globals.holdTalking = down;
    try {
      await _zego.setSidetone(down, volume: _volume);
    } catch (e) {
      RbVoice.instance.logf('按住说话门控失败：$e');
    }
  }

  // ---------------- 界面 ----------------

  Widget _sectionTitle(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(6, 22, 6, 8),
        child: Text(t,
            style: const TextStyle(
                color: _grey, fontSize: 12, letterSpacing: 0.4)),
      );

  Widget _cardBox(List<Widget> children) => Container(
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: _line, width: 0.5),
        ),
        child: Column(children: children),
      );

  Widget _divider() => const Divider(
      height: 0.5, thickness: 0.5, color: _line, indent: 16, endIndent: 16);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _card,
      appBar: AppBar(
        backgroundColor: Colors.white,
        elevation: 0.5,
        titleSpacing: 0,
        leading: CupertinoButton(
          padding: EdgeInsets.zero,
          child: const Icon(CupertinoIcons.back, color: _blue, size: 24),
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text('本机控制台',
            style: TextStyle(
                color: Colors.black, fontSize: 17, fontWeight: FontWeight.w600)),
        centerTitle: true,
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
        children: <Widget>[
          _sectionTitle('单机演示（本机变声 + 本机外放）'),
          _cardBox(<Widget>[
            _switchRow(
              '不等 B 端，自己接通',
              '打开后进电话 App 拨号即自答，声音只在本机外放',
              _demoLocal,
              (bool v) async {
                setState(() => _demoLocal = v);
                await Globals.saveDemoLocal(v);
              },
            ),
            _divider(),
            _modeRow(),
            _divider(),
            _volumeRow(),
          ]),
          const SizedBox(height: 8),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              _demoLocal
                  ? (_fullDuplex
                      ? '全双工：接通后监听常开，边说边把自己变声后的声音外放出去。\n'
                          '外放会被本机麦克风拾回来，靠系统 AEC 压掉；仍觉得浑浊就把音量降到 0.6 左右。'
                      : '按住说话：只有按住时才外放，松手立刻静音，没有尾音回环。')
                  : '未打开单机演示时，通话仍按原来的 A/B 双端流程走。',
              style: const TextStyle(color: _grey, fontSize: 12, height: 1.45),
            ),
          ),
          if (!_fullDuplex && _demoLocal) ...<Widget>[
            const SizedBox(height: 14),
            GestureDetector(
              onTapDown: (TapDownDetails _) => _setHold(true),
              onTapUp: (TapUpDetails _) => _setHold(false),
              onTapCancel: () => _setHold(false),
              onLongPressStart: (LongPressStartDetails _) => _setHold(true),
              onLongPressEnd: (LongPressEndDetails _) => _setHold(false),
              child: Container(
                height: 96,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: _holding ? _blue : Colors.white,
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: _holding ? _blue : _line, width: 0.5),
                ),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: <Widget>[
                    Icon(CupertinoIcons.mic_fill,
                        color: _holding ? Colors.white : _blue, size: 30),
                    const SizedBox(height: 6),
                    Text(
                      _holding ? '正在外放…松手停止' : '按住说话（外放）',
                      style: TextStyle(
                        color: _holding ? Colors.white : Colors.black,
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          _sectionTitle('变声与指令'),
          _cardBox(<Widget>[
            _valueRow(
              '端侧音色',
              Globals.voiceModel.isEmpty
                  ? '原声'
                  : Globals.voiceLabel(Globals.voiceModel),
              voiceAccentFor(Globals.voiceModel),
              _openVoicePicker,
            ),
            _divider(),
            _valueRow('降噪', _denoiseText,
                Globals.denoiseOn ? const Color(0xFF30D158) : _grey, _toggleDenoise),
          ]),
          const SizedBox(height: 12),
          Container(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: _line, width: 0.5),
            ),
            padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                const Text('提示音（本机外放，用来模拟各种接通结果）',
                    style: TextStyle(color: _grey, fontSize: 12)),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    _cmdChip('忙音', 'busy'),
                    _cmdChip('已关机', 'power_off'),
                    _cmdChip('正忙', 'in_call'),
                    _cmdChip('无法接通', 'unreachable'),
                    _cmdChip('空号', 'empty'),
                    _cmdChip('停止', 'stop'),
                  ],
                ),
              ],
            ),
          ),
          _sectionTitle('线路（ZEGO AppID / AppSign）'),
          Padding(
            padding: EdgeInsets.zero,
            child: IdControlPanel(
              canSwitch: true,
              busyText: '保存后下一通生效',
              statusPhase: 'idle',
              statusText: '',
              onSelect: (int index) async {
                await ZegoEndpointStore.ensureLoaded();
                await ZegoEndpointStore.select(index);
                setState(() {});
                _snack('已选：${ZegoEndpointStore.active.name}（下一通生效）');
              },
              onSave: (int appId, String appSign) async {
                await ZegoEndpointStore.ensureLoaded();
                final int idx = await ZegoEndpointStore.upsert(
                    '线路 ${ZegoEndpointStore.endpoints.length + 1}',
                    appId,
                    appSign);
                await ZegoEndpointStore.select(idx);
                setState(() {});
                _snack('已保存并选中：${ZegoEndpointStore.active.name}');
              },
            ),
          ),
          const SizedBox(height: 18),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6),
            child: Text(
              'ID 面板在 XR 上直接生效：保存后本机下一通就用这条线路，不需要另一台设备确认。'
              'B 端（6 Plus）那套「双端同时重建引擎」的限制在这里不适用。',
              style: TextStyle(color: _grey, fontSize: 12, height: 1.45),
            ),
          ),
        ],
      ),
    );
  }

  Widget _switchRow(String title, String sub, bool value,
      ValueChanged<bool> onChanged) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(title,
                    style: const TextStyle(color: Colors.black, fontSize: 15)),
                const SizedBox(height: 2),
                Text(sub, style: const TextStyle(color: _grey, fontSize: 11.5)),
              ],
            ),
          ),
          CupertinoSwitch(
            value: value,
            activeTrackColor: _blue,
            onChanged: onChanged,
          ),
        ],
      ),
    );
  }

  Widget _modeRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          const Text('音频模式',
              style: TextStyle(color: Colors.black, fontSize: 15)),
          const SizedBox(height: 10),
          Container(
            decoration: BoxDecoration(
              color: _card,
              borderRadius: BorderRadius.circular(9),
            ),
            padding: const EdgeInsets.all(2),
            child: Row(
              children: <Widget>[
                _seg('全双工', _fullDuplex, () async {
                  setState(() => _fullDuplex = true);
                  await Globals.saveFullDuplex(true);
                }),
                _seg('按住说话', !_fullDuplex, () async {
                  setState(() => _fullDuplex = false);
                  await Globals.saveFullDuplex(false);
                }),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _seg(String label, bool active, VoidCallback onTap) {
    return Expanded(
      child: Pressable(
        onTap: onTap,
        child: Container(
          height: 32,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: active ? Colors.white : Colors.transparent,
            borderRadius: BorderRadius.circular(7),
            boxShadow: active
                ? const <BoxShadow>[
                    BoxShadow(
                        color: Color(0x1F000000),
                        blurRadius: 3,
                        offset: Offset(0, 1))
                  ]
                : null,
          ),
          child: Text(label,
              style: TextStyle(
                color: active ? Colors.black : _grey,
                fontSize: 13.5,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
              )),
        ),
      ),
    );
  }

  Widget _volumeRow() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 6, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              const Text('监听音量',
                  style: TextStyle(color: Colors.black, fontSize: 15)),
              const Spacer(),
              Text(_volume.toStringAsFixed(2),
                  style: const TextStyle(color: _grey, fontSize: 13)),
            ],
          ),
          slider(),
          const Text('这就是旁人听到的那一路。外放回环明显时先降这里，再考虑切按住说话。',
              style: TextStyle(color: _grey, fontSize: 11.5)),
        ],
      ),
    );
  }

  Widget slider() {
    return Slider(
      value: _volume.clamp(0.0, 1.5),
      min: 0.0,
      max: 1.5,
      divisions: 15,
      activeColor: _blue,
      onChangeEnd: (double v) async {
        await Globals.saveMonitorVolume(v);
        try {
          await _zego.setSidetone(true, volume: v);
        } catch (_) {}
      },
      onChanged: (double v) => setState(() => _volume = v),
    );
  }

  Widget _valueRow(String title, String value, Color accent, VoidCallback onTap) {
    return Pressable(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 13, 12, 13),
        child: Row(
          children: <Widget>[
            Text(title,
                style: const TextStyle(color: Colors.black, fontSize: 15)),
            const Spacer(),
            Container(
              width: 8,
              height: 8,
              decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
            ),
            const SizedBox(width: 6),
            Text(value,
                style: const TextStyle(color: _grey, fontSize: 14)),
            const SizedBox(width: 4),
            const Icon(CupertinoIcons.chevron_right, color: _grey, size: 16),
          ],
        ),
      ),
    );
  }

  Widget _cmdChip(String label, String action) {
    return Pressable(
      onTap: () => _command(action),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        decoration: BoxDecoration(
          color: action == 'stop' ? const Color(0xFFFFEDEA) : _card,
          borderRadius: BorderRadius.circular(15),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: action == 'stop' ? const Color(0xFFFF3B30) : Colors.black,
            fontSize: 13,
          ),
        ),
      ),
    );
  }
}
