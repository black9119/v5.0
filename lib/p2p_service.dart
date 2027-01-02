import 'dart:convert';

import 'package:rb_voice/rb_voice.dart';

import 'zego_service.dart';

/// 点对点（AWDL）通道：信令与状态。
///
/// 为什么要有这一层：原来拨号、振铃、接听、挂机这些控制信令全靠
/// `ZegoExpressEngine.setRoomExtraInfo`——必须有房间、必须有网络。
/// 演示要求"下拉菜单和设置里看不到任何联网痕迹"，那就只能靠两台手机之间的
/// AWDL 直连。音频同理（原生 VPIO + RbP2P），Dart 这边只负责把信令搬到同一条链路上。
class P2PService {
  static final P2PService instance = P2PService._();
  P2PService._();

  bool enabled = false;
  bool connected = false;
  String role = '';
  int jitterMs = 60;

  /// 每 3 秒刷一次状态（界面上的红绿灯靠它）
  void Function()? onStatus;

  bool _hooked = false;

  Future<void> init() async {
    if (!_hooked) {
      _hooked = true;
      RbVoice.instance.onP2PSignal = (String json) => _onSignal(json);
    }
    await refresh();
  }

  Future<void> refresh() async {
    final Map<String, dynamic> st = await RbVoice.instance.p2pStatus();
    enabled = st['enabled'] == true;
    connected = st['connected'] == true;
    role = (st['role'] ?? '').toString();
    final Object? j = st['jitterMs'];
    if (j is num) jitterMs = j.toInt();
    onStatus?.call();
  }

  /// 界面切角色：'A' / 'B' / ''（关闭）。切完要重新查一次状态。
  Future<bool> setRole(String r) async {
    final bool ok = await RbVoice.instance.p2pSetRole(r);
    await refresh();
    RbVoice.instance
        .logf('P2P 角色切换 -> "$r" ok=$ok enabled=$enabled role=$role');
    return ok;
  }

  Future<bool> send(Map<String, dynamic> data) {
    final Map<String, dynamic> payload = Map<String, dynamic>.from(data);
    payload['id'] = DateTime.now().microsecondsSinceEpoch.toString();
    return RbVoice.instance.p2pSendSignal(jsonEncode(payload));
  }

  void _onSignal(String json) {
    // 交给 ZegoService 的既有分发逻辑（invite / accept / hangup / command），
    // 界面层完全不用改，只是信令从房间附加信息换成了 AWDL 数据包。
    ZegoService.instance.handleIncomingSignalJson(json);
  }
}
