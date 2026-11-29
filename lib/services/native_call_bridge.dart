import 'package:flutter/services.dart';

class NativeCallBridge {
  static const MethodChannel _ch =
      MethodChannel('jp.tsunagarucall.tsunagaru_call/call_native');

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
