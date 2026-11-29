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
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? connSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? candSub;
}

class WebRtcCallService {
  MediaStream? _localStream;
  final RTCVideoRenderer localRenderer = RTCVideoRenderer();
  final RTCVideoRenderer _fallbackRemoteRenderer = RTCVideoRenderer();
  bool _renderersInitialized = false;
  bool hasLocalVideo = false;

  final Map<String, _PeerSession> _peers =
      <String, _PeerSession>{};

  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _callDocSub;
  StreamSubscription<QuerySnapshot<Map<String, dynamic>>>? _participantsSub;

  String _callId = '';
  String _myPeerId = '';
  String _myDisplayName = '自分';
  bool _isGroupCall = false;
  bool _videoEnabled = false;
  bool _micEnabled = true;
  bool _speakerOn = false;
  bool _disposed = false;
  bool _remoteEndedNotified = false;
  bool _everHadRemotePeer = false;

  void Function(String)? _onStatus;
  void Function()? _onRemoteEnded;
  void Function()? _onMediaChanged;

  RTCVideoRenderer get remoteRenderer =>
      _peers.values.isNotEmpty ? _peers.values.first.renderer : _fallbackRemoteRenderer;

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
    _videoEnabled = enabled;
    if (_disposed) return;
    final vTracks = _localStream?.getVideoTracks() ?? <MediaStreamTrack>[];
    if (vTracks.isNotEmpty) {
      for (final t in vTracks) {
        t.enabled = enabled;
      }
      hasLocalVideo = enabled;
      _onMediaChanged?.call();
      unawaited(_updateMyParticipantDoc());
      return;
    }

    if (!enabled) {
      hasLocalVideo = false;
      _onMediaChanged?.call();
      return;
    }

    // 音声通話の途中からカメラをONにした場合：映像トラックを追加して全相手と再ネゴシエーション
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
      unawaited(_updateMyParticipantDoc());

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
    _callId = callId;
    _isGroupCall = isGroupCall;
    _videoEnabled = video;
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
    await _activateCallAudio();

    onStatus(video ? 'カメラ・マイクを準備中...' : 'マイクを準備中...');
    try {
      _localStream = await navigator.mediaDevices.getUserMedia(
        <String, dynamic>{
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
                  'frameRate': <String, dynamic>{'ideal': 20},
                }
              : false,
        },
      );
    } catch (_) {
      // カメラ取得失敗時は音声のみでフォールバック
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
    _onMediaChanged?.call();

    final callRef = FirebaseFirestore.instance.collection('calls').doc(_callId);

    // 応答時は status を active にして着信を維持（複数人の途中参加に対応）
    if (!isCaller) {
      try {
        await callRef.set(<String, dynamic>{
          'status': 'active',
          'updatedAt': FieldValue.serverTimestamp(),
        }, SetOptions(merge: true));
      } catch (_) {}
    }

    await _updateMyParticipantDoc();
    _emitStatus();

    // 通話ドキュメント自体の終了監視
    _callDocSub = callRef.snapshots().listen(
      (DocumentSnapshot<Map<String, dynamic>> snap) {
        if (_disposed || !snap.exists) return;
        final data = snap.data();
        final st = (data?['status'] ?? '').toString();
        if (st == 'ended' || st == 'cancelled') {
          _notifyRemoteEndedOnce();
        } else if (st == 'rejected' && !_isGroupCall && _peers.isEmpty) {
          _notifyRemoteEndedOnce();
        }
      },
      onError: (_) {},
    );

    // 参加者リストを監視し、2人でも3人以上でも自動メッシュ接続
    _participantsSub = callRef.collection('participants').snapshots().listen(
      (QuerySnapshot<Map<String, dynamic>> qs) {
        if (_disposed) return;
        final activeIds = <String>{};
        for (final doc in qs.docs) {
          final data = doc.data();
          if (data['active'] == false) continue;
          final pid = doc.id;
          if (pid == _myPeerId) continue;
          activeIds.add(pid);
          final pName = (data['displayName'] ?? '相手').toString();
          if (_peers.containsKey(pid)) {
            _peers[pid]!.displayName = pName;
          } else {
            _everHadRemotePeer = true;
            unawaited(_startPeerSession(pid, pName));
          }
        }

        final removed = _peers.keys
            .where((String id) => !activeIds.contains(id))
            .toList();
        for (final id in removed) {
          unawaited(_closePeerSession(id));
        }

        // 以前誰かと繋がっていて、他の全員が抜けた場合（1対1で相手が切った場合など）
        if (_everHadRemotePeer && activeIds.isEmpty && _peers.isEmpty) {
          _notifyRemoteEndedOnce();
          return;
        }
        _emitStatus();
        _onMediaChanged?.call();
      },
      onError: (_) {},
    );
  }

  Future<void> _updateMyParticipantDoc() async {
    if (_disposed || _callId.isEmpty || _myPeerId.isEmpty) return;
    try {
      await FirebaseFirestore.instance
          .collection('calls')
          .doc(_callId)
          .collection('participants')
          .doc(_myPeerId)
          .set(<String, dynamic>{
        'uid': _myPeerId,
        'displayName': _myDisplayName,
        'video': hasLocalVideo,
        'active': true,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  void _emitStatus() {
    if (_disposed) return;
    final total = _peers.length;
    final connected = connectedPeerCount;
    if (total == 0) {
      _onStatus?.call(
        _isGroupCall
            ? '呼び出し中...（グループメンバーが合流できます）'
            : '相手の応答を待っています...',
      );
    } else if (connected == 0) {
      _onStatus?.call('接続中...（参加 ${total + 1}人）');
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
            ],
          },
        ],
        'sdpSemantics': 'unified-plan',
      };

      final pc = await createPeerConnection(config);
      session.pc = pc;

      if (_localStream != null) {
        for (final track in _localStream!.getTracks()) {
          await pc.addTrack(track, _localStream!);
        }
      }

      final connRef = FirebaseFirestore.instance
          .collection('calls')
          .doc(_callId)
          .collection('connections')
          .doc(pairId);

      pc.onIceCandidate = (RTCIceCandidate cand) {
        if (_disposed || cand.candidate == null || cand.candidate!.isEmpty) return;
        unawaited(
          connRef.collection('candidates').add(<String, dynamic>{
            'from': _myPeerId,
            'candidate': cand.candidate,
            'sdpMid': cand.sdpMid,
            'sdpMLineIndex': cand.sdpMLineIndex ?? 0,
            'createdAt': FieldValue.serverTimestamp(),
          }),
        );
      };

      pc.onTrack = (RTCTrackEvent event) {
        if (_disposed) return;
        if (event.streams.isNotEmpty) {
          session.remoteStream = event.streams.first;
          session.renderer.srcObject = session.remoteStream;
        }
        if (event.track.kind == 'video') {
          session.hasVideo = true;
        }
        session.connected = true;
        unawaited(_activateCallAudio());
        _emitStatus();
        _onMediaChanged?.call();
      };

      pc.onAddStream = (MediaStream stream) {
        if (_disposed) return;
        session.remoteStream = stream;
        session.renderer.srcObject = stream;
        if (stream.getVideoTracks().isNotEmpty) {
          session.hasVideo = true;
        }
        session.connected = true;
        unawaited(_activateCallAudio());
        _emitStatus();
        _onMediaChanged?.call();
      };

      pc.onConnectionState = (RTCPeerConnectionState state) {
        if (_disposed) return;
        if (state == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
          session.connected = true;
          unawaited(_activateCallAudio());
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

      // ICE Candidate の購読
      session.candSub = connRef.collection('candidates').snapshots().listen(
        (QuerySnapshot<Map<String, dynamic>> qs) {
          if (_disposed) return;
          for (final change in qs.docChanges) {
            if (change.type != DocumentChangeType.added) continue;
            final data = change.doc.data();
            if (data == null) continue;
            if ((data['from'] ?? '').toString() == _myPeerId) continue;
            if (session.remoteDescSet) {
              unawaited(_addIceCandidate(session, data));
            } else {
              session.pendingCandidates.add(data);
            }
          }
        },
        onError: (_) {},
      );

      // Offer / Answer の購読
      session.connSub = connRef.snapshots().listen(
        (DocumentSnapshot<Map<String, dynamic>> snap) {
          if (_disposed || !snap.exists) return;
          final data = snap.data();
          if (data == null) return;
          unawaited(_handleConnectionUpdate(session, data));
        },
        onError: (_) {},
      );

      if (isOfferer) {
        await _createAndSendOffer(session);
      }
      _emitStatus();
      _onMediaChanged?.call();
    } catch (_) {
      await _closePeerSession(peerId);
    }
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
      await FirebaseFirestore.instance
          .collection('calls')
          .doc(_callId)
          .collection('connections')
          .doc(session.pairId)
          .set(<String, dynamic>{
        'offer': <String, dynamic>{
          'sdp': offer.sdp,
          'type': offer.type,
          'from': _myPeerId,
        },
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  Future<void> _requestReofferFromOfferer(_PeerSession session) async {
    if (_disposed) return;
    try {
      await FirebaseFirestore.instance
          .collection('calls')
          .doc(_callId)
          .collection('connections')
          .doc(session.pairId)
          .set(<String, dynamic>{
        'reofferRequestedMs': DateTime.now().millisecondsSinceEpoch,
      }, SetOptions(merge: true));
    } catch (_) {}
  }

  Future<void> _handleConnectionUpdate(
    _PeerSession session,
    Map<String, dynamic> data,
  ) async {
    final pc = session.pc;
    if (_disposed || pc == null || session.applyingDesc) return;

    if (session.isOfferer) {
      final reqMs = data['reofferRequestedMs'] is int
          ? data['reofferRequestedMs'] as int
          : 0;
      if (reqMs > session.lastReofferReqMs) {
        session.lastReofferReqMs = reqMs;
        await _createAndSendOffer(session);
        return;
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
                .collection('connections')
                .doc(session.pairId)
                .set(<String, dynamic>{
              'answer': <String, dynamic>{
                'sdp': answer.sdp,
                'type': answer.type,
                'from': _myPeerId,
              },
              'updatedAt': FieldValue.serverTimestamp(),
            }, SetOptions(merge: true));
          } catch (_) {
          } finally {
            session.applyingDesc = false;
          }
        }
      }
    }
  }

  Future<void> _flushPendingCandidates(_PeerSession session) async {
    final items = List<Map<String, dynamic>>.from(
      session.pendingCandidates,
    );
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
    try {
      await pc.addCandidate(
        RTCIceCandidate(
          candStr,
          item['sdpMid']?.toString(),
          item['sdpMLineIndex'] is int ? item['sdpMLineIndex'] as int : 0,
        ),
      );
    } catch (_) {}
  }

  Future<void> _closePeerSession(String peerId) async {
    final session = _peers.remove(peerId);
    if (session == null) return;
    await session.connSub?.cancel();
    await session.candSub?.cancel();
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
    await _participantsSub?.cancel();

    final peerIds = _peers.keys.toList();
    for (final id in peerIds) {
      await _closePeerSession(id);
    }

    // 自分の参加登録を削除し、他に誰も残っていなければ通話自体を終了
    if (_callId.isNotEmpty && _myPeerId.isNotEmpty) {
      final callRef = FirebaseFirestore.instance.collection('calls').doc(_callId);
      try {
        await callRef.collection('participants').doc(_myPeerId).delete();
      } catch (_) {}
      if (notifyRemoteEnd) {
        try {
          final remain = await callRef.collection('participants').get();
          if (remain.docs.isEmpty) {
            await callRef.set(<String, dynamic>{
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
