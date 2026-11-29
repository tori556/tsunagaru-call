import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'native_call_bridge.dart';

class RemotePeerMedia {
  RemotePeerMedia({
    required this.peerId,
    required this.displayName,
    required this.renderer,
    required this.hasVideo,
    required this.connected,
  });

  final String peerId;
  final String displayName;
  final RTCVideoRenderer renderer;
  final bool hasVideo;
  final bool connected;
}

class _PeerSession {
  _PeerSession({
    required this.peerId,
    required this.displayName,
    required this.pairId,
    required this.isOfferer,
  });

  final String peerId;
  String displayName;
  final String pairId;
  final bool isOfferer;
  final RTCVideoRenderer renderer = RTCVideoRenderer();
  bool rendererReady = false;
  RTCPeerConnection? pc;
  MediaStream? remoteStream;
  bool hasVideo = false;
  bool connected = false;
  bool remoteDescSet = false;
  bool applyingDesc = false;
  String? lastOfferSdp;
  String? lastAnswerSdp;
  int lastReofferReqMs = 0;
  final Set<String> addedCandidates = <String>{};
  final List<Map<String, dynamic>> pendingCandidates =
      <Map<String, dynamic>>[];
}

class WebRtcCallService {
  MediaStream? _localStream;
  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _fallbackRemoteRenderer = RTCVideoRenderer();
  bool _renderersInitialized = false;
  bool hasLocalVideo = false;

  final Map<String, _PeerSession> _peers = <String, _PeerSession>{};
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _callDocSub;

  String _callId = '';
  String _myPeerId = '';
  String _myDisplayName = '自分';
  bool _isGroupCall = false;
  bool _micEnabled = true;
  bool _speakerOn = false;
  bool _disposed = false;
  bool _remoteEndedNotified = false;
  bool _everHadRemotePeer = false;
  Map<String, dynamic> _lastCallData = <String, dynamic>{};

  void Function(String)? _onStatus;
  void Function()? _onRemoteEnded;
  void Function()? _onMediaChanged;

  RTCVideoRenderer get remoteRenderer => _peers.values.isNotEmpty
      ? _peers.values.first.renderer
      : _fallbackRemoteRenderer;

  bool get hasRemoteVideo => _peers.values.any((_PeerSession s) => s.hasVideo);

  List<RemotePeerMedia> get remotePeers => _peers.values
      .where((_PeerSession s) => s.rendererReady)
      .map(
        (_PeerSession s) => RemotePeerMedia(
          peerId: s.peerId,
          displayName: s.displayName,
          renderer: s.renderer,
          hasVideo: s.hasVideo,
          connected: s.connected,
        ),
      )
      .toList();

  int get connectedPeerCount =>
      _peers.values.where((_PeerSession s) => s.connected).length;

  Future<void> _ensureBaseRenderers() async {
    if (_renderersInitialized) return;
    await localRenderer.initialize();
    await _fallbackRemoteRenderer.initialize();
    _renderersInitialized = true;
  }

  Future<void> _activateCallAudio() async {
    if (_disposed) return;
    await NativeCallBridge.setCallAudioMode(inCall: true, speakerOn: _speakerOn);
    try {
      await Helper.setSpeakerphoneOn(_speakerOn);
    } catch (_) {}
  }

  Future<void> _activateCallAudioDelayed() async {
    await _activateCallAudio();
    await Future<void>.delayed(const Duration(milliseconds: 450));
    await _activateCallAudio();
  }

  Future<void> setSpeakerphoneOn(bool enabled) async {
    _speakerOn = enabled;
    if (_disposed) return;
    await NativeCallBridge.setCallAudioMode(inCall: true, speakerOn: enabled);
    try {
      await Helper.setSpeakerphoneOn(enabled);
    } catch (_) {}
  }

  void setMicEnabled(bool enabled) {
    _micEnabled = enabled;
    final tracks = _localStream?.getAudioTracks() ?? <MediaStreamTrack>[];
    for (final t in tracks) {
      t.enabled = enabled;
    }
  }

  Future<void> switchCamera() async {
    final vTracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (vTracks.isEmpty) return;
    try {
      await Helper.switchCamera(vTracks.first);
    } catch (_) {}
  }

  Future<void> setCameraEnabled(bool enabled) async {
    if (_disposed) return;
    final vTracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (vTracks.isNotEmpty) {
      for (final t in vTracks) {
        t.enabled = enabled;
      }
      hasLocalVideo = enabled;
      _onMediaChanged?.call();
      unawaited(_updateMyParticipantField(active: true));
      return;
    }

    if (!enabled) {
      hasLocalVideo = false;
      _onMediaChanged?.call();
      return;
    }

    try {
      final camStream = await navigator.mediaDevices.getUserMedia(
        <String, dynamic>{
          'audio': false,
          'video': <String, dynamic>{
            'facingMode': 'user',
            'width': <String, dynamic>{'ideal': 640},
            'height': <String, dynamic>{'ideal': 480},
            'frameRate': <String, dynamic>{'ideal': 20},
          },
        },
      );
      final newVideoTracks = camStream.getVideoTracks();
      if (newVideoTracks.isEmpty || _localStream == null) return;
      for (final track in newVideoTracks) {
        await _localStream!.addTrack(track);
        for (final session in _peers.values) {
          try {
            await session.pc?.addTrack(track, _localStream!);
          } catch (_) {}
        }
      }
      localRenderer.srcObject = _localStream;
      hasLocalVideo = true;
      _onMediaChanged?.call();
      unawaited(_updateMyParticipantField(active: true));

      for (final session in _peers.values) {
        if (session.isOfferer) {
          unawaited(_createAndSendOffer(session));
        } else {
          unawaited(_requestReofferFromOfferer(session));
        }
      }
    } catch (_) {
      hasLocalVideo = false;
      _onMediaChanged?.call();
    }
  }

  Future<void> start({
    required String callId,
    required bool isCaller,
    required bool video,
    required bool micOn,
    required bool speakerOn,
    String? selfId,
    String? displayName,
    bool isGroupCall = false,
    required void Function(String status) onStatus,
    required void Function() onRemoteEnded,
    void Function()? onMediaChanged,
  }) async {
    _disposed = false;
    _remoteEndedNotified = false;
    _everHadRemotePeer = false;
    _lastCallData = <String, dynamic>{};
    _callId = callId;
    _isGroupCall = isGroupCall;
    _micEnabled = micOn;
    _speakerOn = speakerOn;
    _onStatus = onStatus;
    _onRemoteEnded = onRemoteEnded;
    _onMediaChanged = onMediaChanged;

    final authUid = FirebaseAuth.instance.currentUser?.uid ?? '';
    _myPeerId = (selfId != null && selfId.trim().isNotEmpty)
        ? selfId.trim()
        : (authUid.isNotEmpty
            ? authUid
            : 'peer_${DateTime.now().millisecondsSinceEpoch}');
    _myDisplayName = (displayName != null && displayName.trim().isNotEmpty)
        ? displayName.trim()
        : '自分';

    await _ensureBaseRenderers();

    onStatus(video ? 'カメラ・マイクを準備中...' : 'マイクを準備中...');
    try {
      _localStream = await navigator.mediaDevices.getUserMedia(
        <String, dynamic>{
          'audio': true,
          'video': video
              ? <String, dynamic>{
                  'facingMode': 'user',
                  'width': <String, dynamic>{'ideal': 640},
                  'height': <String, dynamic>{'ideal': 480},
                  'frameRate': <String, dynamic>{'ideal': 20},
                }
              : false,
        },
      );
    } catch (_) {
      _localStream = await navigator.mediaDevices.getUserMedia(
        <String, dynamic>{'audio': true, 'video': false},
      );
    }

    if (_disposed) return;

    setMicEnabled(_micEnabled);
    final vTracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    hasLocalVideo = video && vTracks.isNotEmpty;
    if (hasLocalVideo) {
      localRenderer.srcObject = _localStream;
    }
    await _activateCallAudio();
    _onMediaChanged?.call();

    final callRef = FirebaseFirestore.instance.collection('calls').doc(_callId);

    if (!isCaller) {
      try {
        await callRef.set(<String, dynamic>{
          'status': 'active',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (e) {
        onStatus('通話応答の同期に失敗: $e');
      }
    }

    await _updateMyParticipantField(active: true);
    _emitStatus();

    _callDocSub = callRef.snapshots().listen(
      (DocumentSnapshot<Map<String, dynamic>> snap) {
        if (_disposed || !snap.exists) return;
        final data = snap.data();
        if (data == null) return;
        _lastCallData = data;
        unawaited(_handleCallDocSnapshot(data));
      },
      onError: (Object err) {
        if (!_disposed) {
          _onStatus?.call('通話同期エラー: $err');
        }
      },
    );
  }

  Future<void> _updateMyParticipantField({required bool active}) async {
    if (_callId.isEmpty || _myPeerId.isEmpty) return;
    try {
      await FirebaseFirestore.instance.collection('calls').doc(_callId).set(
        <String, dynamic>{
          'participants': <String, dynamic>{
            _myPeerId: <String, dynamic>{
              'uid': _myPeerId,
              'displayName': _myDisplayName,
              'video': hasLocalVideo,
              'active': active,
              'updatedAtMs': DateTime.now().millisecondsSinceEpoch,
            },
          },
          'updatedAt': FieldValue.serverTimestamp(),
        },
        SetOptions(merge: true),
      );
    } catch (e) {
      if (!_disposed) {
        _onStatus?.call('参加登録エラー: $e');
      }
    }
  }

  Future<void> _handleCallDocSnapshot(Map<String, dynamic> data) async {
    if (_disposed) return;

    final st = (data['status'] ?? '').toString();
    if (st == 'ended' || st == 'cancelled') {
      _notifyRemoteEndedOnce();
      return;
    } else if (st == 'rejected' && !_isGroupCall && _peers.isEmpty) {
      _notifyRemoteEndedOnce();
      return;
    }

    final rawParticipants = data['participants'];
    final activeIds = <String>{};
    if (rawParticipants is Map) {
      rawParticipants.forEach((dynamic key, dynamic value) {
        final pid = key.toString();
        if (pid.isEmpty || pid == _myPeerId) return;
        if (value is! Map) return;
        if (value['active'] == false) return;
        activeIds.add(pid);
        final pName = (value['displayName'] ?? '相手').toString();
        if (_peers.containsKey(pid)) {
          _peers[pid]!.displayName = pName;
        } else {
          _everHadRemotePeer = true;
          unawaited(_startPeerSession(pid, pName));
        }
      });
    }

    final removed =
        _peers.keys.where((String id) => !activeIds.contains(id)).toList();
    for (final id in removed) {
      await _closePeerSession(id);
    }

    if (_everHadRemotePeer && activeIds.isEmpty && _peers.isEmpty) {
      _notifyRemoteEndedOnce();
      return;
    }

    final rawMesh = data['mesh'];
    if (rawMesh is Map) {
      for (final session in _peers.values.toList()) {
        final pairObj = rawMesh[session.pairId];
        if (pairObj is Map) {
          unawaited(
            _handleConnectionUpdate(
              session,
              Map<String, dynamic>.from(pairObj),
            ),
          );
        }
      }
    }

    _emitStatus();
    _onMediaChanged?.call();
  }

  void _emitStatus() {
    if (_disposed) return;
    final total = _peers.length;
    final connected = connectedPeerCount;
    if (total == 0) {
      _onStatus?.call(
        _isGroupCall
            ? '呼び出し中...（メンバーが合流できます）'
            : '相手の応答を待っています...',
      );
    } else if (connected == 0) {
      _onStatus?.call('相手と接続中...（${total + 1}人）');
    } else {
      _onStatus?.call('通話中（${connected + 1}人参加）');
    }
  }

  void _notifyRemoteEndedOnce() {
    if (_remoteEndedNotified || _disposed) return;
    _remoteEndedNotified = true;
    _onRemoteEnded?.call();
  }

  String _pairIdFor(String a, String b) {
    return a.compareTo(b) < 0 ? '${a}__$b' : '${b}__$a';
  }

  Future<void> _startPeerSession(String peerId, String displayName) async {
    if (_disposed || _peers.containsKey(peerId)) return;

    final pairId = _pairIdFor(_myPeerId, peerId);
    final isOfferer = _myPeerId.compareTo(peerId) < 0;
    final session = _PeerSession(
      peerId: peerId,
      displayName: displayName,
      pairId: pairId,
      isOfferer: isOfferer,
    );
    _peers[peerId] = session;

    try {
      await session.renderer.initialize();
      session.rendererReady = true;
      if (_disposed) {
        await _closePeerSession(peerId);
        return;
      }

      final config = <String, dynamic>{
        'iceServers': <Map<String, dynamic>>[
          <String, dynamic>{
            'urls': <String>[
              'stun:stun.l.google.com:19302',
              'stun:stun1.l.google.com:19302',
              'stun:stun2.l.google.com:19302',
              'stun:stun3.l.google.com:19302',
              'stun:stun4.l.google.com:19302',
            ],
          },
        ],
        'sdpSemantics': 'unified-plan',
        'iceCandidatePoolSize': 4,
      };

      final pc = await createPeerConnection(config);
      session.pc = pc;

      if (_localStream != null) {
        for (final track in _localStream!.getTracks()) {
          await pc.addTrack(track, _localStream!);
        }
      }

      pc.onIceCandidate = (RTCIceCandidate cand) {
        if (_disposed || cand.candidate == null || cand.candidate!.isEmpty) {
          return;
        }
        unawaited(
          FirebaseFirestore.instance.collection('calls').doc(_callId).set(
            <String, dynamic>{
              'mesh': <String, dynamic>{
                pairId: <String, dynamic>{
                  'ice_$_myPeerId': FieldValue.arrayUnion(<Map<String, dynamic>>[
                    <String, dynamic>{
                      'candidate': cand.candidate,
                      'sdpMid': cand.sdpMid ?? '',
                      'sdpMLineIndex': cand.sdpMLineIndex ?? 0,
                    },
                  ]),
                },
              },
            },
            SetOptions(merge: true),
          ),
        );
      };

      pc.onTrack = (RTCTrackEvent event) {
        if (_disposed) return;
        unawaited(_handleRemoteTrack(session, event));
      };

      pc.onAddStream = (MediaStream stream) {
        if (_disposed) return;
        session.remoteStream = stream;
        for (final t in stream.getAudioTracks()) {
          t.enabled = true;
        }
        if (stream.getVideoTracks().isNotEmpty) {
          session.hasVideo = true;
        }
        session.renderer.srcObject = stream;
        session.connected = true;
        unawaited(_activateCallAudioDelayed());
        _emitStatus();
        _onMediaChanged?.call();
      };

      pc.onConnectionState = (RTCPeerConnectionState state) {
        if (_disposed) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          session.connected = true;
          unawaited(_activateCallAudioDelayed());
          _emitStatus();
          _onMediaChanged?.call();
        } else if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed) {
          session.connected = false;
          if (session.isOfferer) {
            unawaited(_createAndSendOffer(session));
          }
          _emitStatus();
          _onMediaChanged?.call();
        }
      };

      if (isOfferer) {
        await _createAndSendOffer(session);
      }

      final rawMesh = _lastCallData['mesh'];
      if (rawMesh is Map && rawMesh[pairId] is Map) {
        await _handleConnectionUpdate(
          session,
          Map<String, dynamic>.from(rawMesh[pairId] as Map),
        );
      }

      _emitStatus();
      _onMediaChanged?.call();
    } catch (e) {
      if (!_disposed) {
        _onStatus?.call('WebRTC接続エラー: $e');
      }
      await _closePeerSession(peerId);
    }
  }

  Future<void> _handleRemoteTrack(
    _PeerSession session,
    RTCTrackEvent event,
  ) async {
    if (_disposed) return;
    event.track.enabled = true;

    if (event.streams.isNotEmpty) {
      session.remoteStream = event.streams.first;
    } else {
      session.remoteStream ??=
          await createLocalMediaStream('remote_${session.peerId}');
      await session.remoteStream!.addTrack(event.track);
    }

    if (session.remoteStream != null) {
      for (final t in session.remoteStream!.getAudioTracks()) {
        t.enabled = true;
      }
      if (session.remoteStream!.getVideoTracks().isNotEmpty) {
        session.hasVideo = true;
      }
      session.renderer.srcObject = session.remoteStream;
    }

    if (event.track.kind == 'video') {
      session.hasVideo = true;
    }
    session.connected = true;
    unawaited(_activateCallAudioDelayed());
    _emitStatus();
    _onMediaChanged?.call();
  }

  Future<void> _createAndSendOffer(_PeerSession session) async {
    final pc = session.pc;
    if (_disposed || pc == null) return;
    try {
      final offer = await pc.createOffer(<String, dynamic>{
        'offerToReceiveAudio': true,
        'offerToReceiveVideo': true,
      });
      await pc.setLocalDescription(offer);
      session.lastOfferSdp = offer.sdp;
      await FirebaseFirestore.instance.collection('calls').doc(_callId).set(
        <String, dynamic>{
          'mesh': <String, dynamic>{
            session.pairId: <String, dynamic>{
              'offer': <String, dynamic>{
                'sdp': offer.sdp,
                'type': offer.type,
                'from': _myPeerId,
                'ts': DateTime.now().millisecondsSinceEpoch,
              },
            },
          },
        },
        SetOptions(merge: true),
      );
    } catch (_) {}
  }

  Future<void> _requestReofferFromOfferer(_PeerSession session) async {
    if (_disposed) return;
    try {
      await FirebaseFirestore.instance.collection('calls').doc(_callId).set(
        <String, dynamic>{
          'mesh': <String, dynamic>{
            session.pairId: <String, dynamic>{
              'reofferRequestedMs': DateTime.now().millisecondsSinceEpoch,
            },
          },
        },
        SetOptions(merge: true),
      );
    } catch (_) {}
  }

  Future<void> _handleConnectionUpdate(
    _PeerSession session,
    Map<String, dynamic> data,
  ) async {
    final pc = session.pc;
    if (_disposed || pc == null) return;

    if (!session.applyingDesc) {
      if (session.isOfferer) {
        final reqMs = data['reofferRequestedMs'] is int
            ? data['reofferRequestedMs'] as int
            : 0;
        if (reqMs > session.lastReofferReqMs) {
          session.lastReofferReqMs = reqMs;
          await _createAndSendOffer(session);
        }

        final ans = data['answer'];
        if (ans is Map) {
          final sdp = (ans['sdp'] ?? '').toString();
          final type = (ans['type'] ?? 'answer').toString();
          if (sdp.isNotEmpty && sdp != session.lastAnswerSdp) {
            session.applyingDesc = true;
            try {
              await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
              session.lastAnswerSdp = sdp;
              session.remoteDescSet = true;
              await _flushPendingCandidates(session);
            } catch (_) {
            } finally {
              session.applyingDesc = false;
            }
          }
        }
      } else {
        final off = data['offer'];
        if (off is Map) {
          final sdp = (off['sdp'] ?? '').toString();
          final type = (off['type'] ?? 'offer').toString();
          if (sdp.isNotEmpty && sdp != session.lastOfferSdp) {
            session.applyingDesc = true;
            try {
              await pc.setRemoteDescription(RTCSessionDescription(sdp, type));
              session.lastOfferSdp = sdp;
              session.remoteDescSet = true;
              await _flushPendingCandidates(session);
              final answer = await pc.createAnswer(<String, dynamic>{
                'offerToReceiveAudio': true,
                'offerToReceiveVideo': true,
              });
              await pc.setLocalDescription(answer);
              session.lastAnswerSdp = answer.sdp;
              await FirebaseFirestore.instance
                  .collection('calls')
                  .doc(_callId)
                  .set(
                <String, dynamic>{
                  'mesh': <String, dynamic>{
                    session.pairId: <String, dynamic>{
                      'answer': <String, dynamic>{
                        'sdp': answer.sdp,
                        'type': answer.type,
                        'from': _myPeerId,
                        'ts': DateTime.now().millisecondsSinceEpoch,
                      },
                    },
                  },
                },
                SetOptions(merge: true),
              );
            } catch (_) {
            } finally {
              session.applyingDesc = false;
            }
          }
        }
      }
    }

    final remoteIce = data['ice_${session.peerId}'];
    if (remoteIce is List) {
      for (final raw in remoteIce) {
        if (raw is! Map) continue;
        final item = Map<String, dynamic>.from(raw);
        if (session.remoteDescSet) {
          await _addIceCandidate(session, item);
        } else {
          session.pendingCandidates.add(item);
        }
      }
    }
  }

  Future<void> _flushPendingCandidates(_PeerSession session) async {
    final items = List<Map<String, dynamic>>.from(session.pendingCandidates);
    session.pendingCandidates.clear();
    for (final item in items) {
      await _addIceCandidate(session, item);
    }
  }

  Future<void> _addIceCandidate(
    _PeerSession session,
    Map<String, dynamic> item,
  ) async {
    final pc = session.pc;
    if (_disposed || pc == null) return;
    final candStr = (item['candidate'] ?? '').toString();
    if (candStr.isEmpty || !session.addedCandidates.add(candStr)) return;
    final mid = item['sdpMid']?.toString();
    try {
      await pc.addCandidate(
        RTCIceCandidate(
          candStr,
          (mid == null || mid.isEmpty) ? null : mid,
          item['sdpMLineIndex'] is int ? item['sdpMLineIndex'] as int : 0,
        ),
      );
    } catch (_) {}
  }

  Future<void> _closePeerSession(String peerId) async {
    final session = _peers.remove(peerId);
    if (session == null) return;
    try {
      session.renderer.srcObject = null;
      if (session.rendererReady) {
        await session.renderer.dispose();
      }
    } catch (_) {}
    try {
      await session.pc?.close();
    } catch (_) {}
  }

  Future<void> dispose({bool notifyRemoteEnd = true}) async {
    if (_disposed) return;
    _disposed = true;

    await _callDocSub?.cancel();

    final peerIds = _peers.keys.toList();
    for (final id in peerIds) {
      await _closePeerSession(id);
    }

    if (_callId.isNotEmpty && _myPeerId.isNotEmpty) {
      await _updateMyParticipantField(active: false);
      if (notifyRemoteEnd) {
        try {
          var othersActive = false;
          final rawParticipants = _lastCallData['participants'];
          if (rawParticipants is Map) {
            rawParticipants.forEach((dynamic k, dynamic v) {
              if (k.toString() != _myPeerId &&
                  v is Map &&
                  v['active'] == true) {
                othersActive = true;
              }
            });
          }
          if (!othersActive) {
            await FirebaseFirestore.instance
                .collection('calls')
                .doc(_callId)
                .set(<String, dynamic>{
              'status': 'ended',
              'endedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
          }
        } catch (_) {}
      }
    }

    try {
      localRenderer.srcObject = null;
      _fallbackRemoteRenderer.srcObject = null;
      if (_renderersInitialized) {
        await localRenderer.dispose();
        await _fallbackRemoteRenderer.dispose();
        _renderersInitialized = false;
      }
    } catch (_) {}

    try {
      final tracks = _localStream?.getTracks() ?? <MediaStreamTrack>[];
      for (final t in tracks) {
        await t.stop();
      }
      await _localStream?.dispose();
    } catch (_) {}
    _localStream = null;

    await NativeCallBridge.setCallAudioMode(inCall: false, speakerOn: false);
  }
}
