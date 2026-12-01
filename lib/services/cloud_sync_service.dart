import 'dart:typed_data';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
 
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:firebase_storage/firebase_storage.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:http/http.dart' as http;
 
import '../models.dart';
import 'core_services.dart';
 
typedef QuerySnap = QuerySnapshot<JsonMap>;
typedef QuerySub = StreamSubscription<QuerySnap>;
 
final FlutterLocalNotificationsPlugin localNotificationsPlugin =
    FlutterLocalNotificationsPlugin();
 
String ringtoneChannelId(String ringtone) {
  final idx = ringtoneOptions.indexOf(ringtone);
  return 'tsunagaru_call_ring_v2_${idx >= 0 ? idx : 0}';
}
 
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  WidgetsFlutterBinding.ensureInitialized();
  try {
    await Firebase.initializeApp();
  } catch (_) {}
  try {
    const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
    await localNotificationsPlugin.initialize(
      const InitializationSettings(android: androidInit),
    );
  } catch (_) {}

  final data = message.data;
  if (data['type'] == 'incoming_call') {
    final payload = IncomingCallPayload.fromMap(data);
    if (payload.isStale) return;
    await CloudSyncService.showIncomingCallNotification(payload);
  } else if (data['type'] == 'cancel_call') {
    final callId = (data['callId'] ?? '').toString();
    if (callId.isNotEmpty) {
      await localNotificationsPlugin.cancel(callId.hashCode & 0x7fffffff);
    }
  }
}
 
class CloudSyncService {
  QuerySub? _callSub;
  final Set<String> _activeRingingCallIds = <String>{};

  bool isReady = false;
  String? uid;
  String? fcmToken;
  String pushServerUrl = '';
  String pushServerSecret = '';
  final Map<String, List<String>> _callTargetTokens =
      <String, List<String>>{};
  String statusLabel = 'ローカルモード（google-services.json 未設定）';
 
  final Set<String> _handledCallIds = <String>{};
  final Map<String, QuerySub> _msgSubs = <String, QuerySub>{};
  QuerySub? _groupSub;
 
  void Function(IncomingCallPayload payload)? onIncomingCall;
  void Function(String callId)? onCallCancelled;
  void Function(String url, String secret)? onSharedPushConfigChanged;
  bool sharedPushConfigSynced = false;
  StreamSubscription<DocumentSnapshot<Map<String, dynamic>>>? _sharedConfigSub;
  StreamSubscription<String>? _tokenRefreshSub;
 
  Future<void> init({
    required String inviteId,
    required String displayName,
  }) async {
    await _initLocalNotificationChannels();
 
    try {
      await Firebase.initializeApp();
      final auth = FirebaseAuth.instance;
      if (auth.currentUser == null) {
        await auth.signInAnonymously();
      }
      uid = auth.currentUser?.uid;
 
      final fcm = FirebaseMessaging.instance;
      await fcm.requestPermission(alert: true, badge: true, sound: true);
      fcmToken = await fcm.getToken();
      fcm.onTokenRefresh.listen((String newToken) {
        fcmToken = newToken;
        if (uid != null && newToken.isNotEmpty) {
          unawaited(
            FirebaseFirestore.instance.collection('users').doc(uid).set(
              <String, dynamic>{
                'fcmTokens': FieldValue.arrayUnion(<String>[newToken]),
              },
              SetOptions(merge: true),
            ),
          );
        }
      });
 
      FirebaseMessaging.onMessage.listen(_handleRemoteMessage);
      FirebaseMessaging.onMessageOpenedApp.listen(_handleRemoteMessage);
 
      final initialMsg = await fcm.getInitialMessage();
      if (initialMsg != null) {
        _handleRemoteMessage(initialMsg);
      }
 
      isReady = true;
      unawaited(fetchSharedPushConfig());
      _startListeningSharedPushConfig();
      unawaited(syncMyFcmTokenToAllGroups());
      _startTokenRefreshAutoSync();
      statusLabel = 'Firebase 双方向クラウド同期有効';
 
      await syncUserProfile(inviteId: inviteId, displayName: displayName);
    } catch (e, s) {
      isReady = false;
      statusLabel = 'ローカル動作モード（Firebase未接続）';
      ErrorGuard.record('Firebase初期化スキップ（ローカル継続）: $e', s);
    }
  }
 
  Future<void> _initLocalNotificationChannels() async {
    try {
      const androidInit = AndroidInitializationSettings('@mipmap/ic_launcher');
      await localNotificationsPlugin.initialize(
        const InitializationSettings(android: androidInit),
        onDidReceiveNotificationResponse: (NotificationResponse res) {
          if (res.payload != null && res.payload!.isNotEmpty) {
            try {
              final map = jsonDecode(res.payload!) as JsonMap;
              final payload = IncomingCallPayload.fromMap(map);
              if (res.actionId == 'reject_call') {
                unawaited(updateCallStatus(payload.callId, 'rejected'));
                onCallCancelled?.call(payload.callId);
                return;
              }
              if (!payload.isStale) {
                onIncomingCall?.call(payload);
              }
            } catch (_) {}
          }
        },
      );
 
      final launchDetails =
          await localNotificationsPlugin.getNotificationAppLaunchDetails();
      final launchResp = launchDetails?.notificationResponse;
      if (launchDetails?.didNotificationLaunchApp == true &&
          launchResp?.payload != null &&
          launchResp!.payload!.isNotEmpty) {
        try {
          final map = jsonDecode(launchResp.payload!) as JsonMap;
          final payload = IncomingCallPayload.fromMap(map);
          if (!payload.isStale) {
            onIncomingCall?.call(payload);
          }
        } catch (_) {}
      }

      final androidPlugin =
          localNotificationsPlugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      if (androidPlugin != null) {
        await androidPlugin.requestNotificationsPermission();
 
        for (var i = 0; i < ringtoneOptions.length; i++) {
          await androidPlugin.createNotificationChannel(
            AndroidNotificationChannel(
              'tsunagaru_call_ring_v2_$i',
              '着信通知（${ringtoneOptions[i]}）',
              description: 'アプリ終了時にも着信画面・着信音を表示するチャンネル',
              importance: Importance.max,
              playSound: true,
              enableVibration: true,
              audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
            ),
          );
        }
      }
    } catch (e, s) {
      ErrorGuard.record('通知チャンネル初期化エラー: $e', s);
    }
  }
 
  void _handleRemoteMessage(RemoteMessage message) {
    final data = message.data;
    final type = (data['type'] ?? '').toString();
    if (type == 'incoming_call') {
      final payload = IncomingCallPayload.fromMap(data);
      if (payload.isStale) return;
      if (_handledCallIds.contains(payload.callId)) return;
      _handledCallIds.add(payload.callId);
      onIncomingCall?.call(payload);
    } else if (type == 'cancel_call') {
      final callId = (data['callId'] ?? '').toString();
      if (callId.isNotEmpty) {
        localNotificationsPlugin.cancel(callId.hashCode & 0x7fffffff);
        onCallCancelled?.call(callId);
      }
    }
  }
 
  static Future<void> showIncomingCallNotification(
    IncomingCallPayload payload,
  ) async {
    final chId = ringtoneChannelId(payload.ringtone);
    final notifId = payload.callId.hashCode & 0x7fffffff;
    try {
      final androidPlugin =
          localNotificationsPlugin.resolvePlatformSpecificImplementation<
              AndroidFlutterLocalNotificationsPlugin>();
      await androidPlugin?.createNotificationChannel(
        AndroidNotificationChannel(
          chId,
          '着信通知（${payload.ringtone}）',
          description: 'アプリ終了時にも着信画面・着信音を表示するチャンネル',
          importance: Importance.max,
          playSound: true,
          enableVibration: true,
          audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
        ),
      );
    } catch (_) {}

    final details = NotificationDetails(
      android: AndroidNotificationDetails(
        chId,
        '着信通知（${payload.ringtone}）',
        channelDescription: 'tranceferの着信通知',
        importance: Importance.max,
        priority: Priority.max,
        category: AndroidNotificationCategory.call,
        fullScreenIntent: true,
        ongoing: true,
        autoCancel: true,
        playSound: true,
        enableVibration: true,
        visibility: NotificationVisibility.public,
        audioAttributesUsage: AudioAttributesUsage.notificationRingtone,
        additionalFlags: Int32List.fromList(<int>[4]),
        actions: const <AndroidNotificationAction>[
          AndroidNotificationAction(
            'accept_call',
            '応答',
            showsUserInterface: true,
            cancelNotification: true,
          ),
          AndroidNotificationAction(
            'reject_call',
            '拒否',
            showsUserInterface: false,
            cancelNotification: true,
          ),
        ],
      ),
    );
    await localNotificationsPlugin.show(
      notifId,
      '${payload.callerName} から${payload.isVideo ? "ビデオ" : "音声"}着信',
      'グループ: ${payload.groupName}（${payload.ringtone}）',
      details,
      payload: jsonEncode(payload.toMap()),
    );
  }
 
  Future<void> syncUserProfile({
    required String inviteId,
    required String displayName,
    int defaultExpireHours = 0,
    bool showOnline = true,
    bool showLastSeen = true,
    bool shareTyping = true,
  }) async {
    if (!isReady || uid == null) return;
    try {
      final fs = FirebaseFirestore.instance;
      await fs.collection('users').doc(uid).set(<String, dynamic>{
        'inviteId': inviteId,
        'displayName': displayName,
        if (fcmToken != null)
          'fcmTokens': FieldValue.arrayUnion(<String>[fcmToken!]),
        'defaultExpireHours': defaultExpireHours,
        'privacy': <String, dynamic>{
          'showOnlineStatus': showOnline,
          'showLastSeen': showLastSeen,
          'shareTypingStatus': shareTyping,
        },
        'online': true,
        'lastSeenAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
 
      await fs.collection('inviteIndex').doc(inviteId).set(<String, dynamic>{
        'inviteId': inviteId,
        'displayName': displayName,
        'uid': uid,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e, s) {
      ErrorGuard.record('プロフィール同期エラー: $e', s);
    }
  }
 
  void listenMyGroups(void Function(List<ChatGroup> remoteGroups) onUpdate) {
    if (!isReady || uid == null) return;
    _groupSub?.cancel();
    _startCallListener();
    _groupSub = FirebaseFirestore.instance
        .collection('groups')
        .where('memberIds', arrayContains: uid)
        .snapshots()
        .listen(
      (QuerySnap snap) {
        final list = snap.docs.map((doc) {
          final data = JsonMap.from(doc.data())..['id'] = doc.id;
          return ChatGroup.fromJson(data);
        }).toList();
        onUpdate(list);
      },
      onError: (dynamic e, StackTrace s) {
        ErrorGuard.record('グループ購読エラー: $e', s);
      },
    );
  }
 
  void listenGroupMessages(
    String groupId,
    void Function(List<ChatMessage> remoteMessages) onUpdate,
  ) {
    if (!isReady || uid == null) return;
    if (_msgSubs.containsKey(groupId)) return;
    _msgSubs[groupId] = FirebaseFirestore.instance
        .collection('groups')
        .doc(groupId)
        .collection('messages')
        .orderBy('createdAt', descending: false)
        .limitToLast(200)
        .snapshots()
        .listen(
      (QuerySnap snap) {
        final msgs = snap.docs.map((doc) {
          final data = JsonMap.from(doc.data())..['id'] = doc.id;
          return ChatMessage.fromJson(data);
        }).toList();
        onUpdate(msgs);
      },
      onError: (dynamic e, StackTrace s) {
        ErrorGuard.record('メッセージ購読エラー ($groupId): $e', s);
      },
    );
  }
 
  Future<void> syncGroupToCloud(ChatGroup group) async {
    if (!isReady || uid == null) return;
    try {
      final memberIds = <String>{uid!, ...group.memberUids}.toList();
      await FirebaseFirestore.instance
          .collection('groups')
          .doc(group.id)
          .set(<String, dynamic>{
        if (uid != null && fcmToken != null && fcmToken!.isNotEmpty)
          'memberFcmTokens': <String, dynamic>{uid!: fcmToken!},
        'name': group.name,
        'category': group.category,
        'members': group.members,
        'memberIds': memberIds,
        'pinnedMessageId': group.pinnedMessageId,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
 
      await syncMemberSettingToCloud(
        group.id,
        muted: group.muted,
        ringtone: group.ringtone,
      );
    } catch (e, s) {
      ErrorGuard.record('グループ同期エラー: $e', s);
    }
  }
 
  Future<void> syncMemberSettingToCloud(
    String groupId, {
    required bool muted,
    required String ringtone,
  }) async {
    if (!isReady || uid == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('groups')
          .doc(groupId)
          .collection('memberSettings')
          .doc(uid)
          .set(<String, dynamic>{
        'muted': muted,
        'ringtone': ringtone,
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
    } catch (e, s) {
      ErrorGuard.record('トーク設定同期エラー: $e', s);
    }
  }
 
  Future<MemberProfile?> lookupInviteId(String inviteId) async {
    if (!isReady) return null;
    try {
      final doc = await FirebaseFirestore.instance
          .collection('inviteIndex')
          .doc(inviteId.trim().toUpperCase())
          .get();
      if (!doc.exists || doc.data() == null) return null;
      final d = doc.data()!;
      return MemberProfile(
        inviteId: (d['inviteId'] as String?) ?? inviteId,
        name: (d['displayName'] as String?) ?? 'メンバー',
        uid: d['uid'] as String?,
      );
    } catch (e, s) {
      ErrorGuard.record('ID検索エラー: $e', s);
      return null;
    }
  }
 
  Future<MediaAttachment?> uploadFileStream({
    required String groupId,
    required String messageId,
    required File file,
    required String fileName,
    int? fileSizeBytes,
    int? durationSec,
    void Function(double progress)? onProgress,
  }) async {
    if (!isReady) return null;
    try {
      final storagePath = 'groups/$groupId/media/$messageId/$fileName';
      final ref = FirebaseStorage.instance.ref(storagePath);
      await SafeRunner.runWithRetry<void>(
        maxAttempts: 2,
        task: (_) async {
          final uploadTask = ref.putFile(file);
          final sub = uploadTask.snapshotEvents.listen((TaskSnapshot snap) {
            if (snap.totalBytes > 0) {
              onProgress?.call(snap.bytesTransferred / snap.totalBytes);
            }
          });
          try {
            await uploadTask;
          } finally {
            await sub.cancel();
          }
        },
      );
      final url = await ref.getDownloadURL();
      return MediaAttachment(
        fileName: fileName,
        localPath: file.path,
        remoteUrl: url,
        storagePath: storagePath,
        fileSizeBytes: fileSizeBytes,
        durationSec: durationSec,
      );
    } catch (e, s) {
      ErrorGuard.record('Storage送信エラー（ローカル保持継続）: $e', s);
      return null;
    }
  }
 
  Future<void> pushMessageToCloud(String groupId, ChatMessage msg) async {
    if (!isReady || uid == null) return;
    try {
      final fs = FirebaseFirestore.instance;
      if (msg.scheduledFor != null) {
        return;
      } else {
        final data = msg.toJson()..['senderId'] = msg.senderId ?? uid;
        data['createdAt'] = Timestamp.fromDate(msg.createdAt);
        if (msg.expiresAt != null) {
          data['expiresAt'] = Timestamp.fromDate(msg.expiresAt!);
        }
        await fs
            .collection('groups')
            .doc(groupId)
            .collection('messages')
            .doc(msg.id)
            .set(data, SetOptions(merge: true));
      }
    } catch (e, s) {
      ErrorGuard.record('メッセージクラウド同期エラー: $e', s);
    }
  }
 
  Future<void> updateMessageFieldsInCloud(
    String groupId,
    String messageId,
    JsonMap fields,
  ) async {
    if (!isReady || uid == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('groups')
          .doc(groupId)
          .collection('messages')
          .doc(messageId)
          .set(fields, SetOptions(merge: true));
    } catch (e, s) {
      ErrorGuard.record('メッセージ差分同期エラー: $e', s);
    }
  }
 
  Future<void> createCallSignal({
    required String callId,
    required ChatGroup group,
    required String callerName,
    required bool isVideo,
  }) async {
    if (!isReady || uid == null) return;
    try {
      await FirebaseFirestore.instance
          .collection('calls')
          .doc(callId)
          .set(<String, dynamic>{
        'groupId': group.id,
        'groupName': group.name,
        'roomName': 'room_${group.id}_$callId',
        'callerId': uid,
        'callerName': callerName,
        'isVideo': isVideo,
        'ringtone': group.ringtone,
        'status': 'ringing',
        'createdAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      unawaited(syncGroupToCloud(group));
      unawaited(
        _sendCallPush(
          callId: callId,
          group: group,
          callerName: callerName,
          isVideo: isVideo,
        ),
      );
    } catch (e, s) {
      ErrorGuard.record('着信シグナル送信エラー: $e', s);
    }
  }
 
  Future<void> setPresence({
    required bool online,
    bool? showOnline,
    bool? showLastSeen,
  }) async {
    if (!isReady || uid == null) return;
    try {
      final payload = <String, dynamic>{
        'online': online,
        'lastSeenAt': FieldValue.serverTimestamp(),
      };
      if (showOnline != null || showLastSeen != null) {
        final privacy = <String, dynamic>{};
        if (showOnline != null) privacy['showOnlineStatus'] = showOnline;
        if (showLastSeen != null) privacy['showLastSeen'] = showLastSeen;
        payload['privacy'] = privacy;
      }
      await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .set(payload, SetOptions(merge: true));
    } catch (e, s) {
      ErrorGuard.record('オンライン状態の更新失敗: $e', s);
    }
  }

  Future<void> markMessageReadInCloud(
    String groupId,
    String messageId,
    String readerKey,
  ) async {
    if (!isReady || uid == null || readerKey.isEmpty) return;
    try {
      await FirebaseFirestore.instance
          .collection('groups')
          .doc(groupId)
          .collection('messages')
          .doc(messageId)
          .set(
            <String, dynamic>{
              'readBy': FieldValue.arrayUnion(<String>[readerKey]),
            },
            SetOptions(merge: true),
          );
    } catch (e, s) {
      ErrorGuard.record('既読状態の同期失敗: $e', s);
    }
  }

  Stream<Map<String, dynamic>?> watchUserPresence(String peerUid) {
    if (!isReady || peerUid.isEmpty) {
      return const Stream<Map<String, dynamic>?>.empty();
    }
    return FirebaseFirestore.instance
        .collection('users')
        .doc(peerUid)
        .snapshots()
        .map((doc) {
      if (!doc.exists) return null;
      final data = doc.data();
      if (data == null) return null;
      final rawPrivacy = data['privacy'];
      final privacy = rawPrivacy is Map
          ? Map<String, dynamic>.from(rawPrivacy)
          : const <String, dynamic>{};
      DateTime? lastSeen;
      final rawTs = data['lastSeenAt'];
      if (rawTs is Timestamp) {
        lastSeen = rawTs.toDate();
      } else if (rawTs is String) {
        lastSeen = DateTime.tryParse(rawTs);
      }
      DateTime? typingAt;
      final rawTypingTs = data['typingAt'];
      if (rawTypingTs is Timestamp) {
        typingAt = rawTypingTs.toDate();
      } else if (data['typingAtMs'] is int && (data['typingAtMs'] as int) > 0) {
        typingAt = DateTime.fromMillisecondsSinceEpoch(data['typingAtMs'] as int);
      }
      return <String, dynamic>{
        'online': data['online'] == true,
        'lastSeenAt': lastSeen,
        'showOnlineStatus': privacy['showOnlineStatus'] != false,
        'showLastSeen': privacy['showLastSeen'] != false,
        'shareTypingStatus': privacy['shareTypingStatus'] != false,
        'typingGroupId': (data['typingGroupId'] ?? '').toString(),
        'typingAt': typingAt,
      };
    });
  }


  Future<void> _postToPushServer(Map<String, dynamic> body) async {
    final url = pushServerUrl.trim();
    if (url.isEmpty || !url.startsWith('https://')) return;
    try {
      await http
          .post(
            Uri.parse(url),
            headers: const <String, String>{
              'Content-Type': 'application/json',
            },
            body: jsonEncode(body),
          )
          .timeout(const Duration(seconds: 8));
    } catch (e, s) {
      ErrorGuard.record('プッシュ送信サーバー連携エラー: $e', s);
    }
  }

  Future<List<String>> _collectTargetFcmTokens(ChatGroup group) async {
    final fs = FirebaseFirestore.instance;
    final uidSet = <String>{...group.memberUids};
    try {
      final gSnap = await fs.collection('groups').doc(group.id).get();
      final gData = gSnap.data();
      if (gData != null && gData['memberIds'] is List) {
        for (final item in gData['memberIds'] as List) {
          final idStr = item.toString().trim();
          if (idStr.isNotEmpty) uidSet.add(idStr);
        }
      }
    } catch (_) {}
    if (uid != null) uidSet.remove(uid);

    final tokens = <String>{};
    for (final targetUid in uidSet) {
      if (targetUid.isEmpty) continue;
      try {
        final uSnap = await fs.collection('users').doc(targetUid).get();
        final uData = uSnap.data();
        if (uData == null) continue;
        if (uData['fcmTokens'] is List) {
          for (final t in uData['fcmTokens'] as List) {
            final ts = t.toString().trim();
            if (ts.isNotEmpty) tokens.add(ts);
          }
        }
      } catch (_) {}
    }
    try {
      final gSnap = await fs.collection('groups').doc(group.id).get();
      final gData = gSnap.data();
      final rawMap = gData?['memberFcmTokens'];
      if (rawMap is Map) {
        rawMap.forEach((dynamic k, dynamic v) {
          if (k.toString() == uid) return;
          final ts = v.toString().trim();
          if (ts.isNotEmpty) tokens.add(ts);
        });
      }
    } catch (_) {}
    return tokens.toList();
  }

  Future<void> _sendCallPush({
    required String callId,
    required ChatGroup group,
    required String callerName,
    required bool isVideo,
  }) async {
    final url = pushServerUrl.trim();
    if (url.isEmpty || !isReady) return;
    final tokens = await _collectTargetFcmTokens(group);
    if (tokens.isEmpty) return;
    _callTargetTokens[callId] = tokens;
    await _postToPushServer(<String, dynamic>{
      'secret': pushServerSecret.trim(),
      'type': 'incoming_call',
      'tokens': tokens,
      'data': <String, String>{
        'type': 'incoming_call',
        'callId': callId,
        'groupId': group.id,
        'groupName': group.name,
        'callerName': callerName,
        'isVideo': isVideo ? 'true' : 'false',
        'ringtone': group.ringtone,
        'sentAtEpochMs': DateTime.now().millisecondsSinceEpoch.toString(),
      },
    });
  }

  Future<String> sendTestPushToSelf({required String callerName}) async {
    final url = pushServerUrl.trim();
    if (url.isEmpty || !url.startsWith('https://')) {
      return 'https:// で始まるプッシュ送信サーバー URL を入力してください';
    }
    final tok = fcmToken ?? await FirebaseMessaging.instance.getToken();
    if (tok == null || tok.isEmpty) {
      return 'FCM トークンが未取得です。アプリを再起動して確認してください';
    }
    try {
      final res = await http
          .post(
            Uri.parse(url),
            headers: const <String, String>{
              'Content-Type': 'application/json',
            },
            body: jsonEncode(<String, dynamic>{
              'secret': pushServerSecret.trim(),
              'type': 'incoming_call',
              'tokens': <String>[tok],
              'data': <String, String>{
                'type': 'incoming_call',
                'callId': 'push_test_${DateTime.now().millisecondsSinceEpoch}',
                'groupId': 'family',
                'groupName': 'プッシュ連携テスト',
                'callerName': callerName.isEmpty ? 'テスト発信' : callerName,
                'isVideo': 'false',
                'ringtone': '家族ベル',
                'sentAtEpochMs':
                    DateTime.now().millisecondsSinceEpoch.toString(),
              },
            }),
          )
          .timeout(const Duration(seconds: 10));
      if (res.statusCode >= 200 && res.statusCode < 400) {
        return 'プッシュ送信サーバーへ送信しました（HTTP ${res.statusCode}）';
      }
      return 'サーバーエラー（HTTP ${res.statusCode}）: ${res.body}';
    } catch (e) {
      return '送信に失敗しました: $e';
    }
  }

  Future<void> updateCallStatus(String callId, String status) async {
    if (!isReady) return;
    try {
      await FirebaseFirestore.instance
          .collection('calls')
          .doc(callId)
          .set(<String, dynamic>{'status': status}, SetOptions(merge: true));
      if (status == 'ended' || status == 'rejected') {
        final tokens = _callTargetTokens.remove(callId);
        if (tokens != null && tokens.isNotEmpty) {
          unawaited(
            _postToPushServer(<String, dynamic>{
              'secret': pushServerSecret.trim(),
              'type': 'cancel_call',
              'tokens': tokens,
              'data': <String, String>{
                'type': 'cancel_call',
                'callId': callId,
              },
            }),
          );
        }
      }
    } catch (e, s) {
      ErrorGuard.record('通話ステータス更新エラー: $e', s);
    }
  }
 
  
  void _startCallListener() {
    _callSub?.cancel();
    _callSub = FirebaseFirestore.instance
        .collection('calls')
        .where('status', isEqualTo: 'ringing')
        .snapshots()
        .listen((snap) {
      final myUid = uid;
      if (myUid == null || myUid.isEmpty) return;
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final currentIds = <String>{};

      for (final doc in snap.docs) {
        final data = doc.data();
        final callerId = data['callerId']?.toString() ?? '';
        if (callerId.isEmpty || callerId == myUid) continue;

        final groupId = data['groupId']?.toString() ?? '';
        if (_msgSubs.isNotEmpty && !_msgSubs.containsKey(groupId)) continue;

        int sentMs = nowMs;
        final createdAt = data['createdAt'];
        if (createdAt is Timestamp) {
          sentMs = createdAt.millisecondsSinceEpoch;
        } else if (data['sentAtEpochMs'] is int) {
          sentMs = data['sentAtEpochMs'] as int;
        }
        if ((nowMs - sentMs).abs() > 120000) continue;

        currentIds.add(doc.id);
        if (_activeRingingCallIds.add(doc.id)) {
          final payload = IncomingCallPayload(
          callId: doc.id,
          groupId: groupId,
          groupName: data['groupName']?.toString() ?? '着信',
          roomName: data['roomName']?.toString() ?? '',
          callerName: data['callerName']?.toString() ?? '相手',
          isVideo: data['isVideo'] == true,
          ringtone: data['ringtone']?.toString() ?? '標準チャイム',
          sentAtEpochMs: sentMs,
          );
          onIncomingCall?.call(payload);
        }
      }

      final ended = _activeRingingCallIds.difference(currentIds).toList();
      for (final oldId in ended) {
        _activeRingingCallIds.remove(oldId);
        onCallCancelled?.call(oldId);
      }
    }, onError: (Object e, StackTrace s) {
      ErrorGuard.record('着信監視エラー: $e', s);
    });
  }

  void dispose() {
    _callSub?.cancel();
    _groupSub?.cancel();
    for (final sub in _msgSubs.values) {
      sub.cancel();
    }
    _msgSubs.clear();
  }

  Future<bool> fetchSharedPushConfig() async {
    if (!isReady) return false;
    try {
      final snap = await FirebaseFirestore.instance
          .collection('appConfig')
          .doc('pushRelay')
          .get();
      final data = snap.data();
      if (data == null) return false;
      final url = (data['pushServerUrl'] ?? '').toString().trim();
      final secret = (data['pushServerSecret'] ?? '').toString().trim();
      if (url.isEmpty) return false;
      pushServerUrl = url;
      pushServerSecret = secret;
      sharedPushConfigSynced = true;
      onSharedPushConfigChanged?.call(url, secret);
      return true;
    } catch (e, s) {
      ErrorGuard.record('共有プッシュ設定の取得エラー: $e', s);
      return false;
    }
  }

  void _startListeningSharedPushConfig() {
    if (!isReady) return;
    _sharedConfigSub?.cancel();
    _sharedConfigSub = FirebaseFirestore.instance
        .collection('appConfig')
        .doc('pushRelay')
        .snapshots()
        .listen(
      (DocumentSnapshot<Map<String, dynamic>> snap) {
        final data = snap.data();
        if (data == null) return;
        final url = (data['pushServerUrl'] ?? '').toString().trim();
        final secret = (data['pushServerSecret'] ?? '').toString().trim();
        if (url.isEmpty) return;
        if (url != pushServerUrl || secret != pushServerSecret || !sharedPushConfigSynced) {
          pushServerUrl = url;
          pushServerSecret = secret;
          sharedPushConfigSynced = true;
          onSharedPushConfigChanged?.call(url, secret);
        }
      },
      onError: (_) {},
    );
  }

  Future<bool> publishSharedPushConfig({
    required String url,
    required String secret,
  }) async {
    final cleanUrl = url.trim();
    final cleanSecret = secret.trim();
    pushServerUrl = cleanUrl;
    pushServerSecret = cleanSecret;
    if (!isReady || cleanUrl.isEmpty) return false;
    try {
      await FirebaseFirestore.instance
          .collection('appConfig')
          .doc('pushRelay')
          .set(<String, dynamic>{
        'pushServerUrl': cleanUrl,
        'pushServerSecret': cleanSecret,
        'updatedBy': uid ?? '',
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));
      sharedPushConfigSynced = true;
      return true;
    } catch (e, s) {
      ErrorGuard.record('共有プッシュ設定の配信エラー: $e', s);
      return false;
    }
  }


  Future<void> syncMyFcmTokenToAllGroups() async {
    if (!isReady || uid == null) return;
    try {
      var token = (fcmToken ?? '').trim();
      if (token.isEmpty) {
        token = (await FirebaseMessaging.instance.getToken() ?? '').trim();
        if (token.isNotEmpty) {
          fcmToken = token;
        }
      }
      if (token.isEmpty) return;

      final fs = FirebaseFirestore.instance;
      await fs.collection('users').doc(uid).set(<String, dynamic>{
        'fcmTokens': FieldValue.arrayUnion(<String>[token]),
        'updatedAt': FieldValue.serverTimestamp(),
      }, SetOptions(merge: true));

      final groupsSnap = await fs
          .collection('groups')
          .where('memberIds', arrayContains: uid)
          .get();
      for (final doc in groupsSnap.docs) {
        await doc.reference.set(<String, dynamic>{
          'memberFcmTokens': <String, dynamic>{uid!: token},
        }, SetOptions(merge: true));
      }
    } catch (e, s) {
      ErrorGuard.record('全グループFCM自動同期エラー: $e', s);
    }
  }

  void _startTokenRefreshAutoSync() {
    if (!isReady) return;
    _tokenRefreshSub?.cancel();
    _tokenRefreshSub = FirebaseMessaging.instance.onTokenRefresh.listen(
      (String newToken) {
        final clean = newToken.trim();
        if (clean.isEmpty) return;
        fcmToken = clean;
        unawaited(syncMyFcmTokenToAllGroups());
      },
      onError: (_) {},
    );
  }


  Future<void> setTypingStatus({
    required String groupId,
    required bool typing,
    required bool shareTyping,
    required String displayName,
  }) async {
    if (!isReady || uid == null || groupId.isEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final active = typing && shareTyping;
    try {
      await FirebaseFirestore.instance.collection('users').doc(uid).set(
        <String, dynamic>{
          'typingGroupId': active ? groupId : '',
          'typingAtMs': active ? nowMs : 0,
          'typingAt': active ? FieldValue.serverTimestamp() : null,
          'privacy': <String, dynamic>{
            'shareTypingStatus': shareTyping,
          },
        },
        SetOptions(merge: true),
      );
    } catch (_) {}

    try {
      await FirebaseFirestore.instance.collection('groups').doc(groupId).set(
        <String, dynamic>{
          'typingUsers': <String, dynamic>{
            uid!: <String, dynamic>{
              'name': displayName,
              'typing': active,
              'updatedAtMs': nowMs,
              'updatedAt': FieldValue.serverTimestamp(),
            },
          },
        },
        SetOptions(merge: true),
      );
    } catch (_) {}
  }

  Stream<Map<String, dynamic>> watchGroupTypingAndMembers(String groupId) {
    if (!isReady || groupId.isEmpty) {
      return const Stream<Map<String, dynamic>>.empty();
    }
    return FirebaseFirestore.instance
        .collection('groups')
        .doc(groupId)
        .snapshots()
        .map((DocumentSnapshot<Map<String, dynamic>> doc) {
      final data = doc.data();
      if (!doc.exists || data == null) {
        return const <String, dynamic>{
          'typingNames': <String>[],
          'memberIds': <String>[],
        };
      }
      final now = DateTime.now();
      final typingNames = <String>[];
      final rawTyping = data['typingUsers'];
      if (rawTyping is Map) {
        rawTyping.forEach((dynamic k, dynamic v) {
          final peerId = k.toString();
          if (peerId.isEmpty || peerId == uid) return;
          if (v is! Map) return;
          if (v['typing'] != true) return;
          DateTime? updatedAt;
          final rawTs = v['updatedAt'];
          if (rawTs is Timestamp) {
            updatedAt = rawTs.toDate();
          } else if (v['updatedAtMs'] is int && (v['updatedAtMs'] as int) > 0) {
            updatedAt = DateTime.fromMillisecondsSinceEpoch(v['updatedAtMs'] as int);
          }
          if (updatedAt != null && now.difference(updatedAt).inSeconds.abs() <= 20) {
            final name = (v['name'] ?? '相手').toString().trim();
            typingNames.add(name.isEmpty ? '相手' : name);
          }
        });
      }
      final memberIds = <String>[];
      final rawIds = data['memberIds'];
      if (rawIds is List) {
        for (final item in rawIds) {
          final s = item.toString().trim();
          if (s.isNotEmpty) memberIds.add(s);
        }
      }
      return <String, dynamic>{
        'typingNames': typingNames,
        'memberIds': memberIds,
      };
    });
  }

}
