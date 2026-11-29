import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'native_call_bridge.dart';

class WebRtcCallService {
  RTCPeerConnection? _pc;
  MediaStream? _localStream;
  MediaStream? _remoteStream;
  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer remoteRenderer = RTCVideoRenderer();
  bool _renderersInitialized = false;
  bool hasLocalVideo = false;
  bool hasRemoteVideo = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _docSub;
  final Set<String> _addedCandidates = <String>{};
  final List<Map<String, dynamic>> _pendingCandidates =
      <Map<String, dynamic>>[];
  bool _remoteDescSet = false;
  bool _applyingRemoteDesc = false;
  bool _answerCreated = false;
  bool _disposed = false;
  bool _remoteEndedNotified = false;
  bool _speakerOn = false;
  void Function()? _onMediaChanged;

  Future<void> _ensureRenderers() async {
    if (_renderersInitialized) return;
    await localRenderer.initialize();
    await remoteRenderer.initialize();
    _renderersInitialized = true;
  }

  Future<void> _flushPendingCandidates() async {
    if (_disposed || _pc == null || !_remoteDescSet) return;
    final items = List<Map<String, dynamic>>.from(_pendingCandidates);
    _pendingCandidates.clear();
    for (final item in items) {
      if (_disposed || _pc == null) return;
      final candStr = item['candidate']?.toString() ?? '';
      if (candStr.isEmpty || !_addedCandidates.add(candStr)) continue;
      try {
        await _pc!.addCandidate(
          RTCIceCandidate(
            candStr,
            item['sdpMid']?.toString(),
            item['sdpMLineIndex'] is int ? item['sdpMLineIndex'] as int : 0,
          ),
        );
      } catch (_) {}
    }
  }

  Future<void> _activateCallAudio() async {
    if (_disposed) return;
    await NativeCallBridge.setCallAudioMode(inCall: true, speakerOn: _speakerOn);
    try {
      await Helper.setSpeakerphoneOn(_speakerOn);
    } catch (_) {}
  }

  Future<void> setSpeakerphoneOn(bool enabled) async {
    _speakerOn = enabled;
    if (_disposed) return;
    await NativeCallBridge.setCallAudioMode(inCall: true, speakerOn: enabled);
    try {
      await Helper.setSpeakerphoneOn(enabled);
    } catch (_) {}
  }

  Future<void> start({
    required String callId,
    required bool isCaller,
    required bool video,
    required bool micOn,
    bool speakerOn = false,
    required void Function(String status) onStatus,
    void Function()? onRemoteEnded,
    void Function()? onMediaChanged,
  }) async {
    try {
      _speakerOn = speakerOn;
      _onMediaChanged = onMediaChanged;
      onStatus(video ? 'カメラ・音声接続を準備中...' : 'マイク・音声接続を準備中...');
      await NativeCallBridge.dismissIncomingCallPopup();
      await _ensureRenderers();
      await _activateCallAudio();

      try {
        _localStream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': <String, dynamic>{
            'echoCancellation': true,
            'noiseSuppression': true,
            'autoGainControl': true,
          },
          'video': video
              ? <String, dynamic>{
                  'facingMode': 'user',
                  'width': <String, dynamic>{'ideal': 640},
                  'height': <String, dynamic>{'ideal': 480},
                  'frameRate': <String, dynamic>{'ideal': 24},
                }
              : false,
        });
      } catch (_) {
        _localStream = await navigator.mediaDevices.getUserMedia(<String, dynamic>{
          'audio': true,
          'video': video,
        });
      }

      for (final track in _localStream!.getAudioTracks()) {
        track.enabled = micOn;
      }
      final localVideos = _localStream!.getVideoTracks();
      for (final track in localVideos) {
        track.enabled = video;
      }
      if (localVideos.isNotEmpty) {
        localRenderer.srcObject = _localStream;
        hasLocalVideo = video;
        _onMediaChanged?.call();
      }

      final config = <String, dynamic>{
        'sdpSemantics': 'unified-plan',
        'iceServers': <Map<String, dynamic>>[
          <String, dynamic>{'urls': 'stun:stun.l.google.com:19302'},
          <String, dynamic>{'urls': 'stun:stun1.l.google.com:19302'},
          <String, dynamic>{'urls': 'stun:stun2.l.google.com:19302'},
          <String, dynamic>{'urls': 'stun:stun3.l.google.com:19302'},
        ],
      };

      _pc = await createPeerConnection(config);
      for (final track in _localStream!.getTracks()) {
        await _pc!.addTrack(track, _localStream!);
      }

      _pc!.onTrack = (RTCTrackEvent event) async {
        if (_disposed) return;
        if (event.streams.isNotEmpty) {
          _remoteStream = event.streams.first;
        } else {
          _remoteStream ??= await createLocalMediaStream('remote_call_stream');
          await _remoteStream!.addTrack(event.track);
        }
        if (_remoteStream != null) {
          for (final t in _remoteStream!.getAudioTracks()) {
            t.enabled = true;
          }
          for (final t in _remoteStream!.getVideoTracks()) {
            t.enabled = true;
          }
          remoteRenderer.srcObject = _remoteStream;
          if (event.track.kind == 'video' ||
              _remoteStream!.getVideoTracks().isNotEmpty) {
            hasRemoteVideo = true;
          }
        }
        if (event.track.kind == 'audio') {
          event.track.enabled = true;
        }
        _onMediaChanged?.call();
        unawaited(_activateCallAudio());
      };

      _pc!.onAddStream = (MediaStream stream) {
        if (_disposed) return;
        _remoteStream = stream;
        for (final t in stream.getAudioTracks()) {
          t.enabled = true;
        }
        for (final t in stream.getVideoTracks()) {
          t.enabled = true;
        }
        remoteRenderer.srcObject = stream;
        if (stream.getVideoTracks().isNotEmpty) {
          hasRemoteVideo = true;
        }
        _onMediaChanged?.call();
        unawaited(_activateCallAudio());
      };

      _pc!.onIceConnectionState = (RTCIceConnectionState state) {
        if (_disposed) return;
        if (state == RTCIceConnectionState.RTCIceConnectionStateConnected ||
            state == RTCIceConnectionState.RTCIceConnectionStateCompleted) {
          unawaited(_activateCallAudio());
          onStatus(hasRemoteVideo || hasLocalVideo
              ? '通話中（映像・音声接続完了）'
              : '通話中（音声接続完了）');
        } else if (state == RTCIceConnectionState.RTCIceConnectionStateFailed) {
          onStatus('通話接続に失敗しました（通信環境を確認してください）');
        }
      };

      _pc!.onConnectionState = (RTCPeerConnectionState state) {
        if (_disposed) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          unawaited(_activateCallAudio());
          onStatus(hasRemoteVideo || hasLocalVideo
              ? '通話中（映像・音声接続完了）'
              : '通話中（音声接続完了）');
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          onStatus('通話接続に失敗しました（通信環境を確認してください）');
        }
      };

      final callDoc = FirebaseFirestore.instance.collection('calls').doc(callId);
      final myCandField = isCaller ? 'callerCandidates' : 'calleeCandidates';
      final peerCandField = isCaller ? 'calleeCandidates' : 'callerCandidates';

      _pc!.onIceCandidate = (RTCIceCandidate cand) {
        if (cand.candidate == null || _disposed) return;
        callDoc.set(<String, dynamic>{
          myCandField: FieldValue.arrayUnion(<Map<String, dynamic>>[
            <String, dynamic>{
              'candidate': cand.candidate,
              'sdpMid': cand.sdpMid,
              'sdpMLineIndex': cand.sdpMLineIndex,
            },
          ]),
        }, SetOptions(merge: true));
      };

      if (isCaller) {
        final offer = await _pc!.createOffer(<String, dynamic>{
          'offerToReceiveAudio': 1,
          'offerToReceiveVideo': 1,
        });
        await _pc!.setLocalDescription(offer);
        await callDoc.set(<String, dynamic>{
          'offer': <String, dynamic>{'sdp': offer.sdp, 'type': offer.type},
        }, SetOptions(merge: true));
        onStatus('相手の応答を待っています...');
      } else {
        onStatus('発信者と接続中...');
      }

      _docSub = callDoc.snapshots().listen((snap) async {
        if (_disposed || !snap.exists) return;
        final data = snap.data();
        if (data == null) return;

        final status = (data['status'] ?? '').toString();
        if (status == 'ended' || status == 'rejected') {
          if (!_remoteEndedNotified) {
            _remoteEndedNotified = true;
            onStatus(status == 'rejected' ? '相手が着信を拒否しました' : '通話が終了しました');
            onRemoteEnded?.call();
          }
          return;
        }

        try {
          if (!isCaller && !_answerCreated && data['offer'] is Map) {
            _answerCreated = true;
            _applyingRemoteDesc = true;
            final offerMap = Map<String, dynamic>.from(data['offer'] as Map);
            await _pc!.setRemoteDescription(
              RTCSessionDescription(
                offerMap['sdp']?.toString(),
                offerMap['type']?.toString(),
              ),
            );
            _remoteDescSet = true;
            _applyingRemoteDesc = false;
            final answer = await _pc!.createAnswer(<String, dynamic>{
              'offerToReceiveAudio': 1,
              'offerToReceiveVideo': 1,
            });
            await _pc!.setLocalDescription(answer);
            await callDoc.set(<String, dynamic>{
              'answer': <String, dynamic>{'sdp': answer.sdp, 'type': answer.type},
            }, SetOptions(merge: true));
            await _flushPendingCandidates();
          }

          if (isCaller &&
              !_remoteDescSet &&
              !_applyingRemoteDesc &&
              data['answer'] is Map) {
            _applyingRemoteDesc = true;
            final ansMap = Map<String, dynamic>.from(data['answer'] as Map);
            await _pc!.setRemoteDescription(
              RTCSessionDescription(
                ansMap['sdp']?.toString(),
                ansMap['type']?.toString(),
              ),
            );
            _remoteDescSet = true;
            _applyingRemoteDesc = false;
            onStatus('接続経路を確立中...');
            await _flushPendingCandidates();
          }

          if (data[peerCandField] is List) {
            for (final item in data[peerCandField] as List) {
              if (item is! Map) continue;
              final map = Map<String, dynamic>.from(item);
              if (!_remoteDescSet) {
                _pendingCandidates.add(map);
              } else {
                final candStr = map['candidate']?.toString() ?? '';
                if (candStr.isEmpty || !_addedCandidates.add(candStr)) continue;
                await _pc!.addCandidate(
                  RTCIceCandidate(
                    candStr,
                    map['sdpMid']?.toString(),
                    map['sdpMLineIndex'] is int ? map['sdpMLineIndex'] as int : 0,
                  ),
                );
              }
            }
          }
        } catch (e) {
          _applyingRemoteDesc = false;
          if (!_disposed) {
            onStatus('通話接続エラー: $e');
          }
        }
      });
    } catch (e) {
      if (!_disposed) {
        onStatus('通話接続エラー: $e');
      }
    }
  }

  void setMicEnabled(bool enabled) {
    final stream = _localStream;
    if (stream == null) return;
    for (final track in stream.getAudioTracks()) {
      track.enabled = enabled;
    }
  }

  Future<void> setCameraEnabled(bool enabled) async {
    final stream = _localStream;
    if (stream == null) return;
    final videos = stream.getVideoTracks();
    for (final track in videos) {
      track.enabled = enabled;
    }
    hasLocalVideo = enabled && videos.isNotEmpty;
    _onMediaChanged?.call();
  }

  Future<void> switchCamera() async {
    final stream = _localStream;
    if (stream == null) return;
    final videos = stream.getVideoTracks();
    if (videos.isEmpty) return;
    try {
      await Helper.switchCamera(videos.first);
    } catch (_) {}
  }

  Future<void> dispose() async {
    _disposed = true;
    await _docSub?.cancel();
    _docSub = null;
    try {
      await Helper.setSpeakerphoneOn(false);
    } catch (_) {}
    await NativeCallBridge.setCallAudioMode(inCall: false, speakerOn: false);
    if (_renderersInitialized) {
      try {
        localRenderer.srcObject = null;
        remoteRenderer.srcObject = null;
        await localRenderer.dispose();
        await remoteRenderer.dispose();
      } catch (_) {}
      _renderersInitialized = false;
    }
    if (_remoteStream != null) {
      for (final track in _remoteStream!.getTracks()) {
        track.stop();
      }
      await _remoteStream!.dispose();
      _remoteStream = null;
    }
    if (_localStream != null) {
      for (final track in _localStream!.getTracks()) {
        track.stop();
      }
      await _localStream!.dispose();
      _localStream = null;
    }
    await _pc?.close();
    _pc = null;
  }
}
