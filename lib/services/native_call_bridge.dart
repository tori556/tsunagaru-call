import 'package:flutter/services.dart';

class NativeCallBridge {
  static const MethodChannel _ch =
      MethodChannel('jp.tsunagarucall.tsunagaru_call/call_native');

  static void Function(Map<String, dynamic> data)? _actionHandler;
  static bool _handlerRegistered = false;

  static void setCallActionHandler(
    void Function(Map<String, dynamic> data) handler,
  ) {
    _actionHandler = handler;
    if (_handlerRegistered) return;
    _handlerRegistered = true;
    _ch.setMethodCallHandler((MethodCall call) async {
      if (call.method == 'onCallAction' && call.arguments is Map) {
        final data = Map<String, dynamic>.from(call.arguments as Map);
        _actionHandler?.call(data);
      }
    });
  }

  static Future<Map<String, dynamic>?> consumePendingCallAction() async {
    try {
      final res = await _ch.invokeMethod<dynamic>('consumePendingCallAction');
      if (res is Map) {
        return Map<String, dynamic>.from(res);
      }
    } catch (_) {}
    return null;
  }

  static Future<void> startKeepAlive() async {
    try {
      await _ch.invokeMethod<void>('startKeepAlive');
    } catch (_) {}
  }

  static Future<void> stopKeepAlive() async {
    try {
      await _ch.invokeMethod<void>('stopKeepAlive');
    } catch (_) {}
  }

  static Future<void> startRingtone() async {
    try {
      await _ch.invokeMethod<void>('startRingtone');
    } catch (_) {}
  }

  static Future<void> stopRingtone() async {
    try {
      await _ch.invokeMethod<void>('stopRingtone');
    } catch (_) {}
  }

  static Future<void> showIncomingCallPopup({
    required String callId,
    required String groupId,
    required String groupName,
    required String callerName,
    required bool isVideo,
    required String ringtone,
  }) async {
    try {
      await _ch.invokeMethod<void>(
        'showIncomingCallPopup',
        <String, dynamic>{
          'callId': callId,
          'groupId': groupId,
          'groupName': groupName,
          'callerName': callerName,
          'isVideo': isVideo,
          'ringtone': ringtone,
        },
      );
    } catch (_) {}
  }

  static Future<void> dismissIncomingCallPopup() async {
    try {
      await _ch.invokeMethod<void>('dismissIncomingCallPopup');
    } catch (_) {}
  }

  static Future<Map<String, bool>> getCallReadyStatus() async {
    try {
      final res = await _ch.invokeMethod<dynamic>('getCallReadyStatus');
      if (res is Map) {
        return <String, bool>{
          'ignoringBattery': res['ignoringBattery'] == true,
          'canFullScreen': res['canFullScreen'] != false,
        };
      }
    } catch (_) {}
    return <String, bool>{
      'ignoringBattery': false,
      'canFullScreen': true,
    };
  }

  static Future<void> openBatterySettings() async {
    try {
      await _ch.invokeMethod<void>('openBatterySettings');
    } catch (_) {}
  }

  static Future<void> openFullScreenSettings() async {
    try {
      await _ch.invokeMethod<void>('openFullScreenSettings');
    } catch (_) {}
  }

  static Future<void> setCallAudioMode({
    required bool inCall,
    required bool speakerOn,
  }) async {
    try {
      await _ch.invokeMethod<void>('setCallAudioMode', <String, dynamic>{
        'inCall': inCall,
        'speakerOn': speakerOn,
      });
    } catch (_) {}
  }
}
