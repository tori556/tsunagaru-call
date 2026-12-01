import 'dart:async';
import 'dart:convert';
import 'dart:io';
 
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:video_player/video_player.dart';
 
import '../models.dart';
import '../widgets/rich_stamp_widgets.dart';
import '../services/core_services.dart';
import '../store/app_store.dart';
import 'lock_and_qr_screens.dart';
 
class ChatScreen extends StatefulWidget {
  const ChatScreen({
    super.key,
    required this.store,
    required this.groupId,
  });
 
  final AppStore store;
  final String groupId;
 
  @override
  State<ChatScreen> createState() => _ChatScreenState();
}
 
class _ChatScreenState extends State<ChatScreen> {
  final TextEditingController _inputCtrl = TextEditingController();
  final TextEditingController _searchCtrl = TextEditingController();
  final AudioRecorder _recorder = AudioRecorder();
  final AudioPlayer _audioPlayer = AudioPlayer();
  StreamSubscription<PlayerState>? _playerSub;
 
  bool _searching = false;
  bool _silentMode = false;
  bool _isTyping = false;
  bool _recording = false;
  DateTime? _recordStartedAt;
  String? _playingMessageId;
  int? _expireOverride;
  ChatMessage? _replyTarget;
 
  ChatGroup? get _group => widget.store.findGroup(widget.groupId);
 
  StreamSubscription<Map<String, dynamic>?>? _peerPresenceSub;
  String? _watchedPeerUid;
  Map<String, dynamic>? _peerPresence;
  Timer? _presenceRefreshTimer;
  final ScrollController _scrollCtrl = ScrollController();
  StreamSubscription<Map<String, dynamic>>? _groupTypingSub;
  String? _watchedGroupId;
  List<String> _remoteTypingNames = <String>[];
  List<String> _cloudMemberIds = <String>[];
  Timer? _typingStopTimer;
  String? _lastTrackedMessageId;
  int _lastTrackedMessageCount = 0;
  bool _didInitialScroll = false;

  @override
  void initState() {
    super.initState();
    widget.store.setActiveGroup(widget.groupId);
    final g = _group;
    if (g != null) {
      if (g.draft.isNotEmpty) {
        _inputCtrl.text = g.draft;
      }
      _ensureGroupTypingWatch(g.id);
      _ensurePeerPresenceWatch(g);
    }
    _presenceRefreshTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted) setState(() {});
    });
    _playerSub = _audioPlayer.playerStateStream.listen((PlayerState st) {
      if (st.processingState == ProcessingState.completed && mounted) {
        setState(() => _playingMessageId = null);
      }
    });
  }
 
  @override
  void dispose() {
    widget.store.clearActiveGroup(widget.groupId);
    if (_isTyping) {
      unawaited(
        widget.store.cloud.setTypingStatus(
          groupId: widget.groupId,
          typing: false,
          shareTyping: widget.store.shareTypingStatus,
          displayName: widget.store.myName,
        ),
      );
    }
    _typingStopTimer?.cancel();
    _groupTypingSub?.cancel();
    _peerPresenceSub?.cancel();
    _presenceRefreshTimer?.cancel();
    _scrollCtrl.dispose();
    _playerSub?.cancel();
    _inputCtrl.dispose();
    _searchCtrl.dispose();
    _recorder.dispose();
    _audioPlayer.dispose();
    super.dispose();
  }

  String? _resolveDirectPeerUid(ChatGroup group) {
    final myUid = widget.store.cloud.uid;
    if (myUid == null || myUid.isEmpty) return null;
    final combined = <String>{...group.memberUids, ..._cloudMemberIds};
    final others = combined
        .where((String u) => u.isNotEmpty && u != myUid)
        .toList();
    if (others.length == 1 && group.members.length <= 2) {
      return others.first;
    }
    return null;
  }

  void _ensureGroupTypingWatch(String groupId) {
    if (_watchedGroupId == groupId) return;
    _watchedGroupId = groupId;
    _groupTypingSub?.cancel();
    _groupTypingSub = null;
    _remoteTypingNames = <String>[];
    _cloudMemberIds = <String>[];
    _groupTypingSub = widget.store.cloud
        .watchGroupTypingAndMembers(groupId)
        .listen((Map<String, dynamic> info) {
      if (!mounted) return;
      final nextTyping =
          (info['typingNames'] as List<dynamic>? ?? const <dynamic>[])
              .map((dynamic e) => e.toString())
              .toList();
      final nextMembers =
          (info['memberIds'] as List<dynamic>? ?? const <dynamic>[])
              .map((dynamic e) => e.toString())
              .toList();
      setState(() {
        _remoteTypingNames = nextTyping;
        _cloudMemberIds = nextMembers;
      });
      final g = _group;
      if (g != null) {
        _ensurePeerPresenceWatch(g);
      }
    });
  }

  void _ensurePeerPresenceWatch(ChatGroup group) {
    final peerUid = _resolveDirectPeerUid(group);
    if (peerUid == _watchedPeerUid) return;
    _watchedPeerUid = peerUid;
    _peerPresenceSub?.cancel();
    _peerPresenceSub = null;
    _peerPresence = null;
    if (peerUid == null) return;
    _peerPresenceSub = widget.store.cloud
        .watchUserPresence(peerUid)
        .listen((Map<String, dynamic>? data) {
      if (!mounted) return;
      setState(() => _peerPresence = data);
    });
  }

  void _setLocalTyping(String groupId, bool typing) {
    _typingStopTimer?.cancel();
    final changed = typing != _isTyping;
    _isTyping = typing;
    if (typing) {
      _typingStopTimer = Timer(const Duration(seconds: 5), () {
        if (!mounted) return;
        _isTyping = false;
        unawaited(
          widget.store.cloud.setTypingStatus(
            groupId: groupId,
            typing: false,
            shareTyping: widget.store.shareTypingStatus,
            displayName: widget.store.myName,
          ),
        );
      });
    }
    if (changed || typing) {
      unawaited(
        widget.store.cloud.setTypingStatus(
          groupId: groupId,
          typing: typing,
          shareTyping: widget.store.shareTypingStatus,
          displayName: widget.store.myName,
        ),
      );
    }
  }

  void _scrollToBottom({bool animated = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
      final target = _scrollCtrl.position.maxScrollExtent;
      if (animated) {
        _scrollCtrl.animateTo(
          target,
          duration: const Duration(milliseconds: 260),
          curve: Curves.easeOut,
        );
      } else {
        _scrollCtrl.jumpTo(target);
      }
    });
  }

  String _csvCell(String raw) {
    final escaped = raw.replaceAll('"', '""');
    if (escaped.contains(',') ||
        escaped.contains('"') ||
        escaped.contains('\n') ||
        escaped.contains('\r')) {
      return '"$escaped"';
    }
    return escaped;
  }

  Future<void> _exportPollToCsv(ChatGroup group, ChatMessage message) async {
    final poll = message.poll;
    if (poll == null) return;
    try {
      var totalVotes = 0;
      for (var i = 0; i < poll.options.length; i++) {
        totalVotes += (poll.votes[i.toString()] ?? const <String>[]).length;
      }

      final now = DateTime.now();
      String two(int v) => v.toString().padLeft(2, '0');
      final stamp =
          '${now.year}${two(now.month)}${two(now.day)}_${two(now.hour)}${two(now.minute)}${two(now.second)}';
      final humanTime =
          '${now.year}/${two(now.month)}/${two(now.day)} ${two(now.hour)}:${two(now.minute)}:${two(now.second)}';

      final lines = <String>[
        '項目,内容',
        'グループ名,${_csvCell(group.name)}',
        '質問,${_csvCell(poll.question)}',
        '作成者,${_csvCell(message.sender)}',
        '出力日時,${_csvCell(humanTime)}',
        '総投票数,$totalVotes',
        '',
        '番号,選択肢,得票数,得票率(%),投票者一覧',
      ];

      final voterRows = <String>[];
      for (var i = 0; i < poll.options.length; i++) {
        final option = poll.options[i];
        final voters = poll.votes[i.toString()] ?? const <String>[];
        final rate = totalVotes == 0
            ? '0.0%'
            : '${(voters.length * 100 / totalVotes).toStringAsFixed(1)}%';
        lines.add(
          '${i + 1},${_csvCell(option)},${voters.length},$rate,${_csvCell(voters.join("、"))}',
        );
        for (final voter in voters) {
          voterRows.add('${_csvCell(voter)},${_csvCell(option)}');
        }
      }

      if (voterRows.isNotEmpty) {
        lines.add('');
        lines.add('投票者,選択した項目');
        lines.addAll(voterRows);
      }

      final csvText = '${lines.join('\r\n')}\r\n';
      final bytes = <int>[0xEF, 0xBB, 0xBF, ...utf8.encode(csvText)];
      final fileName = 'trancefer_poll_$stamp.csv';

      File? savedFile;
      final candidateDirs = <Directory>[
        Directory('/storage/emulated/0/Download'),
      ];
      try {
        final extDownloads = await getExternalStorageDirectories(
          type: StorageDirectory.downloads,
        );
        if (extDownloads != null) {
          candidateDirs.addAll(extDownloads);
        }
      } catch (_) {}
      try {
        candidateDirs.add(await getApplicationDocumentsDirectory());
      } catch (_) {}

      for (final dir in candidateDirs) {
        try {
          if (!await dir.exists()) {
            await dir.create(recursive: true);
          }
          final f = File('${dir.path}/$fileName');
          await f.writeAsBytes(bytes, flush: true);
          savedFile = f;
          break;
        } catch (_) {
          continue;
        }
      }

      if (savedFile == null) {
        throw Exception('保存先フォルダに書き込めませんでした');
      }

      final filePath = savedFile.path;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('投票結果を保存しました: $fileName'),
            action: SnackBarAction(
              label: '開く',
              onPressed: () {
                unawaited(OpenFilex.open(filePath));
              },
            ),
          ),
        );
      }
      try {
        await OpenFilex.open(filePath);
      } catch (_) {}
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('投票結果の保存に失敗しました: $e')),
        );
      }
    }
  }

  String _formatPeerStatusLine(ChatGroup group) {
    final peerUid = _resolveDirectPeerUid(group);
    final p = _peerPresence;
    final now = DateTime.now();

    // 1. 相手が入力中かどうかを優先表示（自分の入力状態は表示しない）
    if (_remoteTypingNames.isNotEmpty) {
      if (peerUid != null) {
        return '入力中...';
      }
      return '${_remoteTypingNames.join("・")}が入力中...';
    }
    if (peerUid != null && p != null) {
      final allowTyping = p['shareTypingStatus'] != false;
      final typingGroupId = (p['typingGroupId'] ?? '').toString();
      final typingAt = p['typingAt'] as DateTime?;
      final isTypingFresh =
          typingAt != null && now.difference(typingAt).inSeconds.abs() <= 20;
      if (allowTyping && typingGroupId == group.id && isTypingFresh) {
        return '入力中...';
      }
    }

    if (peerUid == null) {
      return '${group.members.length}人';
    }
    if (p == null) return 'オフライン';
    final allowOnline = p['showOnlineStatus'] != false;
    final allowLastSeen = p['showLastSeen'] != false;
    final isFlagOnline = p['online'] == true;
    final lastSeen = p['lastSeenAt'] as DateTime?;
    final isFresh =
        lastSeen != null && now.difference(lastSeen).inSeconds <= 90;

    if (allowOnline && isFlagOnline && isFresh) {
      return 'オンライン';
    }
    if (allowLastSeen && lastSeen != null) {
      final hh = lastSeen.hour.toString().padLeft(2, '0');
      final mm = lastSeen.minute.toString().padLeft(2, '0');
      final sameDay = lastSeen.year == now.year &&
          lastSeen.month == now.month &&
          lastSeen.day == now.day;
      if (sameDay) {
        return 'オフライン（最終接続 $hh:$mm）';
      }
      return 'オフライン（最終接続 ${lastSeen.month}/${lastSeen.day} $hh:$mm）';
    }
    if (!allowOnline && !allowLastSeen) {
      return '${group.members.length}人';
    }
    return 'オフライン';
  }

  Future<void> _sendNow({Duration? delay}) async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    await widget.store.sendMessage(
      widget.groupId,
      text: text,
      expireHoursOverride: _expireOverride,
      silent: _silentMode,
      replyToId: _replyTarget?.id,
      replyPreview: _replyTarget != null
          ? '${_replyTarget!.sender}: ${_replyTarget!.text}'
          : null,
      scheduleDelay: delay,
    );
    _inputCtrl.clear();
    _setLocalTyping(widget.groupId, false);
    _scrollToBottom(animated: true);
    if (!mounted) return;
    setState(() {
      _replyTarget = null;
      _isTyping = false;
    });
    if (delay != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${delay.inMinutes}分後に予約送信をセットしました')),
      );
    }
  }
 
  Future<void> _toggleVoiceRecord() async {
    try {
      if (_recording) {
        final path = await _recorder.stop();
        final sec = _recordStartedAt != null
            ? DateTime.now().difference(_recordStartedAt!).inSeconds.clamp(1, 600)
            : 1;
        setState(() {
          _recording = false;
          _recordStartedAt = null;
        });
        if (path != null && mounted) {
          final size = await File(path).length();
          await widget.store.sendMessage(
            widget.groupId,
            text: '🎤 ボイスメッセージ（$sec秒）',
            kind: 'voice',
            expireHoursOverride: _expireOverride,
            silent: _silentMode,
            media: MediaAttachment(
              fileName: 'voice_${DateTime.now().millisecondsSinceEpoch}.m4a',
              localPath: path,
              fileSizeBytes: size,
              durationSec: sec,
            ),
          );
        }
      } else {
        if (!await _recorder.hasPermission()) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text('マイク権限を許可してください')),
            );
          }
          return;
        }
        final dir = await getTemporaryDirectory();
        final outPath =
            '${dir.path}/voice_${DateTime.now().millisecondsSinceEpoch}.m4a';
        await _recorder.start(
          const RecordConfig(encoder: AudioEncoder.aacLc),
          path: outPath,
        );
        setState(() {
          _recording = true;
          _recordStartedAt = DateTime.now();
        });
      }
    } catch (e, s) {
      ErrorGuard.record('ボイス録音エラー: $e', s);
      if (mounted) setState(() => _recording = false);
    }
  }
 
  Future<void> _playVoice(ChatMessage msg) async {
    try {
      if (_playingMessageId == msg.id) {
        await _audioPlayer.stop();
        setState(() => _playingMessageId = null);
        return;
      }
      final media = msg.media;
      if (media == null) return;
      if (media.localPath != null && File(media.localPath!).existsSync()) {
        await _audioPlayer.setFilePath(media.localPath!);
      } else if (media.remoteUrl != null) {
        await _audioPlayer.setUrl(media.remoteUrl!);
      } else {
        return;
      }
      setState(() => _playingMessageId = msg.id);
      unawaited(_audioPlayer.play());
    } catch (e, s) {
      ErrorGuard.record('ボイス再生エラー: $e', s);
      if (mounted) setState(() => _playingMessageId = null);
    }
  }
 
  void _openStampPicker() {
    int mode = 0; // 0:すべて 1:文字入り 2:文字なし 3:絵文字 4:アニメ 5:GIF
    String selectedCategory = 'すべて';
    String query = '';
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext bc) => StatefulBuilder(
        builder: (BuildContext sheetCtx, StateSetter setSheetState) {
          final q = query.trim().toLowerCase();
          final filtered = stampCatalog.where((StampItem st) {
            if (mode == 1 && st.type != StampMediaType.stampText) return false;
            if (mode == 2 && st.type != StampMediaType.stampNoText) return false;
            if (mode == 3 && st.type != StampMediaType.emoji) return false;
            if (mode == 4 && st.type != StampMediaType.animation) return false;
            if (mode == 5 && st.type != StampMediaType.gif) return false;
            if (selectedCategory != 'すべて' && st.category != selectedCategory) {
              return false;
            }
            if (q.isNotEmpty) {
              final hay = '${st.emoji} ${st.label} ${st.category}'.toLowerCase();
              if (!hay.contains(q)) return false;
            }
            return true;
          }).toList();

          final bool compactOnly = mode == 2 || mode == 3;
          final int cols = compactOnly ? 5 : 3;
          final double aspect = compactOnly ? 1.0 : 0.92;

          return SafeArea(
            top: false,
            child: SizedBox(
              height: MediaQuery.of(sheetCtx).size.height * 0.78,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 10, 8, 4),
                    child: Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            'スタンプ・絵文字・アニメ・GIF（${filtered.length}件）',
                            style: const TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.bold,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        IconButton(
                          icon: const Icon(Icons.close),
                          onPressed: () => Navigator.of(bc).pop(),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                    child: TextField(
                      onChanged: (String v) => setSheetState(() => query = v),
                      decoration: const InputDecoration(
                        hintText: 'キーワード検索（例: おはよう、ありがとう、犬）',
                        prefixIcon: Icon(Icons.search, size: 20),
                        isDense: true,
                        border: OutlineInputBorder(),
                        contentPadding: EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: Row(
                      children: <Widget>[
                        ChoiceChip(
                          label: const Text('すべて(1500)'),
                          selected: mode == 0,
                          onSelected: (_) => setSheetState(() => mode = 0),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('文字入り(300)'),
                          selected: mode == 1,
                          onSelected: (_) => setSheetState(() => mode = 1),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('文字なし(300)'),
                          selected: mode == 2,
                          onSelected: (_) => setSheetState(() => mode = 2),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('絵文字(300)'),
                          selected: mode == 3,
                          onSelected: (_) => setSheetState(() => mode = 3),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('アニメ(300)'),
                          selected: mode == 4,
                          onSelected: (_) => setSheetState(() => mode = 4),
                        ),
                        const SizedBox(width: 6),
                        ChoiceChip(
                          label: const Text('GIF(300)'),
                          selected: mode == 5,
                          onSelected: (_) => setSheetState(() => mode = 5),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  SizedBox(
                    height: 38,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      children: <Widget>[
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: FilterChip(
                            label: const Text('すべて'),
                            selected: selectedCategory == 'すべて',
                            onSelected: (_) =>
                                setSheetState(() => selectedCategory = 'すべて'),
                          ),
                        ),
                        ...stampCategories.map(
                          (String cat) => Padding(
                            padding: const EdgeInsets.only(right: 6),
                            child: FilterChip(
                              label: Text(cat),
                              selected: selectedCategory == cat,
                              onSelected: (_) =>
                                  setSheetState(() => selectedCategory = cat),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: GridView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 4, 12, 16),
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: cols,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: aspect,
                      ),
                      itemCount: filtered.length,
                      itemBuilder: (_, int i) {
                        final st = filtered[i];
                        final accent = Color(st.colorValue);
                        final bool isAnim = st.type == StampMediaType.animation;
                        final bool isGif = st.type == StampMediaType.gif;
                        return InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () {
                            Navigator.of(bc).pop();
                            widget.store.sendMessage(
                              widget.groupId,
                              text: st.messageText,
                              kind: 'stamp',
                              expireHoursOverride: _expireOverride,
                              silent: _silentMode,
                            );
                          },
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 5,
                            ),
                            decoration: BoxDecoration(
                              color: isGif
                                  ? accent.withAlpha(24)
                                  : (isAnim ? accent.withAlpha(14) : Colors.white),
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(
                                color: accent.withAlpha(isGif || isAnim ? 120 : 70),
                              ),
                            ),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: <Widget>[
                                if (isGif || isAnim)
                                  Align(
                                    alignment: Alignment.topRight,
                                    child: Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 5,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: isGif
                                            ? const Color(0xFFD93025)
                                            : accent,
                                        borderRadius: BorderRadius.circular(6),
                                      ),
                                      child: Text(
                                        isGif ? 'GIF' : 'アニメ',
                                        style: const TextStyle(
                                          color: Colors.white,
                                          fontSize: 8,
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                    ),
                                  ),
                                if (isGif && st.frames.length >= 2)
                                  Text(
                                    '${st.frames.first}${st.frames.last}',
                                    style: const TextStyle(
                                      fontSize: 22,
                                      height: 1.1,
                                    ),
                                  )
                                else
                                  Text(
                                    st.emoji,
                                    style: TextStyle(
                                      fontSize: st.hasText ? 26 : 32,
                                      height: 1.1,
                                    ),
                                  ),
                                if (st.hasText) ...<Widget>[
                                  const SizedBox(height: 3),
                                  Text(
                                    st.label,
                                    textAlign: TextAlign.center,
                                    maxLines: 2,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.bold,
                                      color: accent,
                                      height: 1.15,
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }
 
  void _openAttachmentSheet() {
    showModalBottomSheet<void>(
      context: context,
      builder: (BuildContext bc) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.photo),
              title: const Text('写真を送信'),
              onTap: () {
                Navigator.of(bc).pop();
                _pickAndSendPhoto(viewOnce: false);
              },
            ),
            ListTile(
              leading: const Icon(Icons.looks_one, color: Colors.deepOrange),
              title: const Text('写真を「1回だけ表示」で送信'),
              subtitle: const Text('表示完了して閉じると再表示できなくなります'),
              onTap: () {
                Navigator.of(bc).pop();
                _pickAndSendPhoto(viewOnce: true);
              },
            ),
            ListTile(
              leading: const Icon(Icons.movie),
              title: const Text('軽量動画メッセージ（最大15秒）'),
              onTap: () {
                Navigator.of(bc).pop();
                _pickAndSendShortVideo();
              },
            ),
            ListTile(
              leading: const Icon(Icons.attach_file, color: Color(0xFF1B8A5A)),
              title: const Text('PDF・あらゆるファイルを送信（容量制限なし）'),
              subtitle: const Text('Wi-Fi外ではサイズ付き確認ポップアップを表示'),
              onTap: () {
                Navigator.of(bc).pop();
                _pickAndSendAnyFile();
              },
            ),
          ],
        ),
      ),
    );
  }
 
  Future<void> _pickAndSendPhoto({required bool viewOnce}) async {
    try {
      final picked = await ImagePicker().pickImage(
        source: ImageSource.gallery,
        imageQuality: 85,
      );
      if (picked == null || !mounted) return;
      final size = await File(picked.path).length();
      final ok = await NetworkGuard.confirmIfNotWifi(
        context,
        actionName: viewOnce ? '1回表示写真の送信' : '写真の送信',
        warnOnNonWifi: widget.store.warnOnNonWifi,
        fileSizeBytes: size,
      );
      if (!ok || !mounted) return;
 
      await widget.store.sendMessage(
        widget.groupId,
        text: viewOnce ? '👁 1回だけ表示の写真' : '🖼 写真',
        kind: 'photo',
        viewOncePhoto: viewOnce,
        expireHoursOverride: _expireOverride,
        silent: _silentMode,
        media: MediaAttachment(
          fileName: picked.name,
          localPath: picked.path,
          fileSizeBytes: size,
        ),
      );
    } catch (e, s) {
      ErrorGuard.record('写真選択エラー: $e', s);
    }
  }
 
  Future<void> _pickAndSendShortVideo() async {
    try {
      final picked = await ImagePicker().pickVideo(
        source: ImageSource.gallery,
        maxDuration: const Duration(seconds: 15),
      );
      if (picked == null || !mounted) return;
      final size = await File(picked.path).length();
      final ok = await NetworkGuard.confirmIfNotWifi(
        context,
        actionName: '軽量動画の送信',
        warnOnNonWifi: widget.store.warnOnNonWifi,
        fileSizeBytes: size,
      );
      if (!ok || !mounted) return;
 
      await widget.store.sendMessage(
        widget.groupId,
        text: '🎬 軽量動画メッセージ',
        kind: 'video',
        expireHoursOverride: _expireOverride,
        silent: _silentMode,
        media: MediaAttachment(
          fileName: picked.name,
          localPath: picked.path,
          fileSizeBytes: size,
        ),
      );
    } catch (e, s) {
      ErrorGuard.record('動画選択エラー: $e', s);
    }
  }
 
  Future<void> _pickAndSendAnyFile() async {
    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.any,
        withData: false,
      );
      if (res == null || res.files.isEmpty || !mounted) return;
      final f = res.files.single;
      if (f.path == null) return;
      final ok = await NetworkGuard.confirmIfNotWifi(
        context,
        actionName: 'ファイル送信（${f.name}）',
        warnOnNonWifi: widget.store.warnOnNonWifi,
        fileSizeBytes: f.size,
      );
      if (!ok || !mounted) return;
 
      await widget.store.sendMessage(
        widget.groupId,
        text: '📎 ${f.name}',
        kind: 'file',
        expireHoursOverride: _expireOverride,
        silent: _silentMode,
        media: MediaAttachment(
          fileName: f.name,
          localPath: f.path,
          fileSizeBytes: f.size,
        ),
      );
    } catch (e, s) {
      ErrorGuard.record('ファイル選択エラー: $e', s);
    }
  }
 
  Future<void> _openMediaFile(MediaAttachment media) async {
    if (media.localPath != null && File(media.localPath!).existsSync()) {
      await OpenFilex.open(media.localPath!);
    } else if (media.remoteUrl != null) {
      await ExternalAppLauncher.openUrl(context, media.remoteUrl!);
    }
  }
 
  Future<void> _openPhotoViewer(ChatMessage msg) async {
    final media = msg.media;
    if (media == null) return;
    if (msg.viewOncePhoto && msg.isViewedOnceBy(widget.store.myViewerKey)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('この写真は閲覧済みのため再表示できません')),
      );
      return;
    }
 
    var renderedFrame = false;
 
    await showDialog<void>(
      context: context,
      builder: (BuildContext dc) => Dialog.fullscreen(
        backgroundColor: Colors.black,
        child: Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            foregroundColor: Colors.white,
            title: Text(msg.viewOncePhoto ? '1回だけ表示（閉じると消去）' : media.fileName),
          ),
          body: Center(
            child: media.localPath != null && File(media.localPath!).existsSync()
                ? InteractiveViewer(
                    child: Image.file(
                      File(media.localPath!),
                      frameBuilder: (BuildContext _, Widget child, int? frame, bool __) {
                        if (frame != null) renderedFrame = true;
                        return child;
                      },
                    ),
                  )
                : media.remoteUrl != null
                    ? InteractiveViewer(
                        child: Image.network(
                          media.remoteUrl!,
                          frameBuilder:
                              (BuildContext _, Widget child, int? frame, bool __) {
                            if (frame != null) renderedFrame = true;
                            return child;
                          },
                          loadingBuilder:
                              (BuildContext _, Widget child, ImageChunkEvent? p) {
                            if (p == null) return child;
                            return const CircularProgressIndicator();
                          },
                          errorBuilder: (_, __, ___) => const Text(
                            '通信エラーで画像を読み込めませんでした（回数は消費されません）',
                            style: TextStyle(color: Colors.white),
                          ),
                        ),
                      )
                    : const Text('画像データが見つかりません',
                        style: TextStyle(color: Colors.white)),
          ),
        ),
      ),
    );
 
    if (msg.viewOncePhoto && renderedFrame) {
      await widget.store.markViewOncePhotoViewed(widget.groupId, msg.id);
    }
  }
 
  Future<void> _openVideoViewer(MediaAttachment media) async {
    await showDialog<void>(
      context: context,
      builder: (_) => _VideoPlayerDialog(media: media),
    );
  }
 
  Future<void> _openPollDialog() async {
    final qCtrl = TextEditingController();
    final o1 = TextEditingController(text: '賛成');
    final o2 = TextEditingController(text: '別日にしたい');
    final o3 = TextEditingController();
 
    try {
      final ok = await showDialog<bool>(
        context: context,
        builder: (BuildContext dc) => AlertDialog(
          title: const Text('簡易投票を作成'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(controller: qCtrl, decoration: const InputDecoration(labelText: '質問')),
                TextField(controller: o1, decoration: const InputDecoration(labelText: '選択肢 1')),
                TextField(controller: o2, decoration: const InputDecoration(labelText: '選択肢 2')),
                TextField(controller: o3, decoration: const InputDecoration(labelText: '選択肢 3（任意）')),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(dc).pop(false), child: const Text('キャンセル')),
            FilledButton(onPressed: () => Navigator.of(dc).pop(true), child: const Text('送信')),
          ],
        ),
      );
 
      if (ok == true && qCtrl.text.trim().isNotEmpty) {
        final opts = <String>[o1.text.trim(), o2.text.trim(), o3.text.trim()]
            .where((e) => e.isNotEmpty)
            .toList();
        if (opts.length >= 2) {
          await widget.store.sendMessage(
            widget.groupId,
            text: '📊 投票: ${qCtrl.text.trim()}',
            expireHoursOverride: _expireOverride,
            silent: _silentMode,
            poll: PollData(
              question: qCtrl.text.trim(),
              options: opts,
              votes: <String, List<String>>{},
            ),
          );
        }
      }
    } finally {
      disposeControllersSafely(<ChangeNotifier>[qCtrl, o1, o2, o3]);
    }
  }
 
  String _formatScheduleDateTime(DateTime dt) {
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    return '${dt.year}年${dt.month}月${dt.day}日 $hh:$mm';
  }

  Future<void> _sendScheduledText(DateTime targetAt) async {
    final text = _inputCtrl.text.trim();
    if (text.isEmpty) return;
    await widget.store.sendMessage(
      widget.groupId,
      text: text,
      expireHoursOverride: _expireOverride,
      silent: _silentMode,
      replyToId: _replyTarget?.id,
      replyPreview: _replyTarget != null
          ? '${_replyTarget!.sender}: ${_replyTarget!.text}'
          : null,
      scheduledFor: targetAt,
    );
    _inputCtrl.clear();
    if (!mounted) return;
    setState(() {
      _replyTarget = null;
      _isTyping = false;
    });
    final hh = targetAt.hour.toString().padLeft(2, '0');
    final mm = targetAt.minute.toString().padLeft(2, '0');
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${targetAt.month}月${targetAt.day}日 $hh:$mm に予約送信をセットしました',
        ),
      ),
    );
  }

  Future<void> _openScheduledListSheet(ChatGroup group) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext bc) => AnimatedBuilder(
        animation: widget.store,
        builder: (_, __) {
          final current = widget.store.findGroup(group.id) ?? group;
          final list = List<ChatMessage>.from(current.scheduledMessages)
            ..sort((a, b) {
              final ad = a.scheduledFor ?? a.createdAt;
              final bd = b.scheduledFor ?? b.createdAt;
              return ad.compareTo(bd);
            });
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 20),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Text(
                        '予約送信の一覧（${list.length}件）',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.of(bc).pop(),
                      ),
                    ],
                  ),
                  if (list.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Text('予約中のメッセージはありません'),
                    )
                  else
                    ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 320),
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: list.length,
                        separatorBuilder: (_, __) => const Divider(height: 1),
                        itemBuilder: (_, int i) {
                          final item = list[i];
                          final dt = item.scheduledFor ?? item.createdAt;
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            leading: const Icon(
                              Icons.schedule_send,
                              color: Color(0xFF1B8A5A),
                            ),
                            title: Text(
                              _formatScheduleDateTime(dt),
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 13,
                              ),
                            ),
                            subtitle: Text(
                              item.text,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                            trailing: IconButton(
                              tooltip: '予約を取り消す',
                              icon: const Icon(Icons.delete_outline, color: Colors.redAccent),
                              onPressed: () async {
                                await widget.store.cancelScheduledMessage(
                                  current.id,
                                  item.id,
                                );
                              },
                            ),
                          );
                        },
                      ),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openSchedulePicker() async {
    if (_inputCtrl.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('先に送信したい文章を入力してください')),
      );
      return;
    }
    final now0 = DateTime.now();
    DateTime selected = DateTime(
      now0.year,
      now0.month,
      now0.day,
      now0.hour,
      now0.minute,
    ).add(const Duration(minutes: 10));

    final chosen = await showModalBottomSheet<DateTime>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext bc) => StatefulBuilder(
        builder: (BuildContext sheetCtx, StateSetter setSheetState) {
          final isPast = !selected.isAfter(DateTime.now());
          return SafeArea(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                16,
                14,
                16,
                MediaQuery.of(sheetCtx).viewPadding.bottom + 24,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      const Icon(Icons.schedule_send, color: Color(0xFF1B8A5A)),
                      const SizedBox(width: 8),
                      const Text(
                        '送信日時を指定（予約送信）',
                        style: TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const Spacer(),
                      IconButton(
                        icon: const Icon(Icons.close),
                        onPressed: () => Navigator.of(bc).pop(),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Container(
                    padding: const EdgeInsets.all(14),
                    decoration: BoxDecoration(
                      color: const Color(0xFFF1F8F5),
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: isPast ? Colors.redAccent : const Color(0x661B8A5A),
                      ),
                    ),
                    child: Column(
                      children: <Widget>[
                        Text(
                          _formatScheduleDateTime(selected),
                          style: const TextStyle(
                            fontSize: 20,
                            fontWeight: FontWeight.bold,
                            color: Color(0xFF145339),
                          ),
                        ),
                        if (isPast)
                          const Padding(
                            padding: EdgeInsets.only(top: 4),
                            child: Text(
                              '現在より後の日時を選んでください',
                              style: TextStyle(
                                color: Colors.redAccent,
                                fontSize: 12,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.calendar_today, size: 18),
                          label: Text('${selected.month}月${selected.day}日 を変更'),
                          onPressed: () async {
                            final now = DateTime.now();
                            final pickedDate = await showDatePicker(
                              context: sheetCtx,
                              initialDate: selected.isBefore(now) ? now : selected,
                              firstDate: DateTime(now.year, now.month, now.day),
                              lastDate: now.add(const Duration(days: 365)),
                            );
                            if (pickedDate != null) {
                              setSheetState(() {
                                selected = DateTime(
                                  pickedDate.year,
                                  pickedDate.month,
                                  pickedDate.day,
                                  selected.hour,
                                  selected.minute,
                                );
                              });
                            }
                          },
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          icon: const Icon(Icons.access_time, size: 18),
                          label: Text(
                            '${selected.hour.toString().padLeft(2, '0')}:${selected.minute.toString().padLeft(2, '0')} を変更',
                          ),
                          onPressed: () async {
                            final pickedTime = await showTimePicker(
                              context: sheetCtx,
                              initialTime: TimeOfDay.fromDateTime(selected),
                            );
                            if (pickedTime != null) {
                              setSheetState(() {
                                selected = DateTime(
                                  selected.year,
                                  selected.month,
                                  selected.day,
                                  pickedTime.hour,
                                  pickedTime.minute,
                                );
                              });
                            }
                          },
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      ActionChip(
                        label: const Text('10分後'),
                        onPressed: () {
                          final t = DateTime.now().add(const Duration(minutes: 10));
                          setSheetState(() {
                            selected = DateTime(t.year, t.month, t.day, t.hour, t.minute);
                          });
                        },
                      ),
                      ActionChip(
                        label: const Text('1時間後'),
                        onPressed: () {
                          final t = DateTime.now().add(const Duration(hours: 1));
                          setSheetState(() {
                            selected = DateTime(t.year, t.month, t.day, t.hour, t.minute);
                          });
                        },
                      ),
                      ActionChip(
                        label: const Text('明日の朝8:00'),
                        onPressed: () {
                          final t = DateTime.now().add(const Duration(days: 1));
                          setSheetState(() {
                            selected = DateTime(t.year, t.month, t.day, 8, 0);
                          });
                        },
                      ),
                      ActionChip(
                        label: const Text('明日の夜20:00'),
                        onPressed: () {
                          final t = DateTime.now().add(const Duration(days: 1));
                          setSheetState(() {
                            selected = DateTime(t.year, t.month, t.day, 20, 0);
                          });
                        },
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  FilledButton.icon(
                    onPressed: isPast ? null : () => Navigator.of(bc).pop(selected),
                    icon: const Icon(Icons.check),
                    label: const Text('この日時で予約送信する'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    if (chosen != null) {
      await _sendScheduledText(chosen);
    }
  }
 
  void _openMentionPicker(ChatGroup group) {
    showModalBottomSheet<void>(
      context: context,
      builder: (BuildContext bc) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: group.members
              .map(
                (String name) => ListTile(
                  leading: const Icon(Icons.alternate_email),
                  title: Text('@$name'),
                  onTap: () {
                    Navigator.of(bc).pop();
                    _inputCtrl.text = '${_inputCtrl.text}@$name ';
                    _inputCtrl.selection = TextSelection.fromPosition(
                      TextPosition(offset: _inputCtrl.text.length),
                    );
                    widget.store.updateDraft(group.id, _inputCtrl.text);
                  },
                ),
              )
              .toList(),
        ),
      ),
    );
  }
 
  void _openMemberManager(ChatGroup group) {
    final myDisplayName = widget.store.displayNameForGroup(group.id);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (BuildContext bc) => StatefulBuilder(
        builder: (_, StateSetter setLocal) {
          final addableContacts = widget.store.contacts
              .where((c) => !group.members.contains(c.name))
              .toList();
          return SafeArea(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '${group.name} のメンバー管理（${group.members.length}人）',
                          style: const TextStyle(
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ),
                      FilledButton.icon(
                        onPressed: () async {
                          Navigator.of(bc).pop();
                          await Navigator.of(context).push<void>(
                            MaterialPageRoute<void>(
                              builder: (_) => AddMemberScreen(
                                store: widget.store,
                                initialGroupId: group.id,
                                initialTab: 2,
                              ),
                            ),
                          );
                          if (mounted) setState(() {});
                        },
                        icon: const Icon(Icons.qr_code_scanner, size: 18),
                        label: const Text('QR・ID追加'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  const Text('現在のメンバー',
                      style: TextStyle(fontWeight: FontWeight.bold)),
                  const SizedBox(height: 4),
                  for (final member in List<String>.from(group.members))
                    ListTile(
                      dense: true,
                      leading: CircleAvatar(
                        radius: 16,
                        child: Text(initialLetter(member)),
                      ),
                      title: Text(member),
                      trailing: (member == myDisplayName ||
                              member == widget.store.myName)
                          ? const Chip(label: Text('自分'))
                          : IconButton(
                              tooltip: 'グループから削除',
                              icon: const Icon(Icons.person_remove,
                                  color: Colors.red),
                              onPressed: () async {
                                final ok = await showDialog<bool>(
                                  context: bc,
                                  builder: (BuildContext dc) => AlertDialog(
                                    title: const Text('メンバーを削除'),
                                    content: Text(
                                      '「$member」を「${group.name}」から外しますか？',
                                    ),
                                    actions: <Widget>[
                                      TextButton(
                                        onPressed: () =>
                                            Navigator.of(dc).pop(false),
                                        child: const Text('キャンセル'),
                                      ),
                                      FilledButton(
                                        style: FilledButton.styleFrom(
                                          backgroundColor: Colors.red,
                                        ),
                                        onPressed: () =>
                                            Navigator.of(dc).pop(true),
                                        child: const Text('外す'),
                                      ),
                                    ],
                                  ),
                                );
                                if (ok == true) {
                                  await widget.store.removeMemberFromGroup(
                                    group.id,
                                    member,
                                  );
                                  if (bc.mounted) setLocal(() {});
                                }
                              },
                            ),
                    ),
                  if (addableContacts.isNotEmpty) ...<Widget>[
                    const Divider(),
                    const Text('登録済み友だちから追加',
                        style: TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 4),
                    for (final c in addableContacts)
                      ListTile(
                        dense: true,
                        leading: CircleAvatar(
                          radius: 16,
                          child: Text(initialLetter(c.name)),
                        ),
                        title: Text(c.name),
                        subtitle: Text('ID: ${c.inviteId}'),
                        trailing: OutlinedButton.icon(
                          onPressed: () async {
                            await widget.store.addContactToGroup(group.id, c);
                            if (bc.mounted) setLocal(() {});
                          },
                          icon: const Icon(Icons.add, size: 16),
                          label: const Text('追加'),
                        ),
                      ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  void _openTalkSettings(ChatGroup group) {
    showModalBottomSheet<void>(
      context: context,
      builder: (BuildContext bc) => StatefulBuilder(
        builder: (_, StateSetter setLocal) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text('${group.name} の通知・着信音設定',
                    style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
                SwitchListTile(
                  title: const Text('このトークの通知をミュート'),
                  value: group.muted,
                  onChanged: (bool v) {
                    setLocal(() => group.muted = v);
                    widget.store.updateTalkSettings(group, muted: v);
                  },
                ),
                const Text('カスタム着信音（5種）', style: TextStyle(fontWeight: FontWeight.bold)),
                for (final tone in ringtoneOptions)
                  ListTile(
                    dense: true,
                    title: Text(tone),
                    trailing: group.ringtone == tone
                        ? const Icon(Icons.check_circle, color: Color(0xFF1B8A5A))
                        : null,
                    onTap: () {
                      setLocal(() => group.ringtone = tone);
                      widget.store.updateTalkSettings(group, ringtone: tone);
                    },
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
 
  void _openMessageActions(ChatGroup group, ChatMessage msg) {
    showModalBottomSheet<void>(
      context: context,
      builder: (BuildContext bc) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                children: reactionEmojis
                    .map(
                      (String e) => InkWell(
                        onTap: () {
                          Navigator.of(bc).pop();
                          widget.store.toggleReaction(group.id, msg.id, e);
                        },
                        child: Text(e, style: const TextStyle(fontSize: 26)),
                      ),
                    )
                    .toList(),
              ),
            ),
            const Divider(height: 1),
            ListTile(
              leading: const Icon(Icons.reply),
              title: const Text('引用して返信'),
              onTap: () {
                Navigator.of(bc).pop();
                setState(() => _replyTarget = msg);
              },
            ),
            ListTile(
              leading: const Icon(Icons.push_pin),
              title: Text(group.pinnedMessageId == msg.id ? 'ピン留め解除' : '画面上部にピン留め'),
              onTap: () {
                Navigator.of(bc).pop();
                widget.store.togglePin(
                  group,
                  group.pinnedMessageId == msg.id ? null : msg.id,
                );
              },
            ),
            ListTile(
              leading: const Icon(Icons.forward),
              title: const Text('別トークへ転送'),
              onTap: () {
                Navigator.of(bc).pop();
                _openForwardDialog(group, msg);
              },
            ),
            if (!msg.deletedForAll && msg.sender == widget.store.myName) ...<Widget>[
              ListTile(
                leading: const Icon(Icons.edit),
                title: const Text('メッセージを編集'),
                onTap: () {
                  Navigator.of(bc).pop();
                  _openEditDialog(group, msg);
                },
              ),
              ListTile(
                leading: const Icon(Icons.delete_forever, color: Colors.red),
                title: const Text('全員側から削除'),
                onTap: () {
                  Navigator.of(bc).pop();
                  widget.store.deleteMessageForAll(group.id, msg);
                },
              ),
            ],
          ],
        ),
      ),
    );
  }
 
  Future<void> _openEditDialog(ChatGroup group, ChatMessage msg) async {
    final ctrl = TextEditingController(text: msg.text);
    try {
      final ok = await showDialog<bool>(
        context: context,
        builder: (BuildContext dc) => AlertDialog(
          title: const Text('メッセージを編集'),
          content: TextField(controller: ctrl, maxLines: 3),
          actions: <Widget>[
            TextButton(onPressed: () => Navigator.of(dc).pop(false), child: const Text('キャンセル')),
            FilledButton(onPressed: () => Navigator.of(dc).pop(true), child: const Text('保存')),
          ],
        ),
      );
      if (ok == true && ctrl.text.trim().isNotEmpty) {
        widget.store.editMessage(group.id, msg, ctrl.text.trim());
      }
    } finally {
      disposeControllersSafely(<ChangeNotifier>[ctrl]);
    }
  }
 
  void _openForwardDialog(ChatGroup source, ChatMessage msg) {
    final others = widget.store.groups.where((g) => g.id != source.id).toList();
    if (others.isEmpty) return;
    showDialog<void>(
      context: context,
      builder: (BuildContext dc) => SimpleDialog(
        title: const Text('転送先のトークを選択'),
        children: others
            .map(
              (ChatGroup target) => SimpleDialogOption(
                onPressed: () {
                  Navigator.of(dc).pop();
                  widget.store.sendMessage(
                    target.id,
                    text: msg.text,
                    kind: msg.kind,
                    media: msg.viewOncePhoto ? null : msg.media,
                    forwardedFrom: source.name,
                  );
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text('「${target.name}」へ転送しました')),
                  );
                },
                child: Text(target.name),
              ),
            )
            .toList(),
      ),
    );
  }
 
  String _remainingText(DateTime expiresAt) {
    final diff = expiresAt.difference(DateTime.now());
    if (diff.isNegative) return 'まもなく消去';
    if (diff.inHours >= 1) return '残り${diff.inHours}時間${diff.inMinutes % 60}分';
    return '残り${diff.inMinutes + 1}分';
  }
 
  Widget _buildMessageBody(ChatMessage m) {
    if (m.deletedForAll) {
      return Text(m.text, style: const TextStyle(fontStyle: FontStyle.italic));
    }
    if (m.kind == 'stamp') {
      return RichStampBubble(text: m.text);
    }
    if (m.kind == 'voice' && m.media != null) {
      final playing = _playingMessageId == m.id;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          IconButton(
            onPressed: () => _playVoice(m),
            icon: Icon(playing ? Icons.stop_circle : Icons.play_circle),
          ),
          Flexible(child: Text(m.text)),
        ],
      );
    }
    if (m.kind == 'photo' && m.media != null) {
      if (m.viewOncePhoto) {
        final alreadyViewed = m.isViewedOnceBy(widget.store.myViewerKey);
        return OutlinedButton.icon(
          onPressed: alreadyViewed ? null : () => _openPhotoViewer(m),
          icon: Icon(alreadyViewed ? Icons.visibility_off : Icons.looks_one),
          label: Text(alreadyViewed ? '1回表示写真（閲覧済み・消去）' : '1回だけ表示の写真を開く'),
        );
      }
      return InkWell(
        onTap: () => _openPhotoViewer(m),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (m.media!.localPath != null && File(m.media!.localPath!).existsSync())
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.file(
                  File(m.media!.localPath!),
                  height: 150,
                  width: 220,
                  fit: BoxFit.cover,
                ),
              )
            else if (m.media!.remoteUrl != null)
              ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: Image.network(
                  m.media!.remoteUrl!,
                  height: 150,
                  width: 220,
                  fit: BoxFit.cover,
                ),
              )
            else
              Text(m.text),
          ],
        ),
      );
    }
    if (m.kind == 'video' && m.media != null) {
      return OutlinedButton.icon(
        onPressed: () => _openVideoViewer(m.media!),
        icon: const Icon(Icons.play_arrow),
        label: Text('軽量動画を再生 (${formatBytes(m.media!.fileSizeBytes)})'),
      );
    }
    if (m.kind == 'file' && m.media != null) {
      return OutlinedButton.icon(
        onPressed: () => _openMediaFile(m.media!),
        icon: const Icon(Icons.insert_drive_file),
        label: Text(
          '${m.media!.fileName} (${formatBytes(m.media!.fileSizeBytes)})',
          overflow: TextOverflow.ellipsis,
        ),
      );
    }
    return Text(m.text);
  }
 
  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: widget.store,
      builder: (BuildContext context, _) {
        final group = _group;
        if (group == null) {
          return const Scaffold(body: Center(child: Text('トークが見つかりません')));
        }
 
        final query = _searchCtrl.text.trim().toLowerCase();
        final visibleMessages = query.isEmpty
            ? group.messages
            : group.messages
                .where((m) =>
                    m.text.toLowerCase().contains(query) ||
                    m.sender.toLowerCase().contains(query) ||
                    (m.media?.fileName.toLowerCase().contains(query) ?? false))
                .toList();
 
        ChatMessage? pinned;
        if (group.pinnedMessageId != null) {
          for (final m in group.messages) {
            if (m.id == group.pinnedMessageId) {
              pinned = m;
              break;
            }
          }
        }
 
        _ensureGroupTypingWatch(group.id);
        _ensurePeerPresenceWatch(group);
        final statusLine = _formatPeerStatusLine(group);

        if (!_searching && visibleMessages.isNotEmpty) {
          final latestId = visibleMessages.last.id;
          final msgCount = visibleMessages.length;
          if (!_didInitialScroll) {
            _didInitialScroll = true;
            _lastTrackedMessageId = latestId;
            _lastTrackedMessageCount = msgCount;
            _scrollToBottom(animated: false);
            Future<void>.delayed(const Duration(milliseconds: 180), () {
              if (mounted) _scrollToBottom(animated: false);
            });
          } else if (latestId != _lastTrackedMessageId ||
              msgCount > _lastTrackedMessageCount) {
            _lastTrackedMessageId = latestId;
            _lastTrackedMessageCount = msgCount;
            _scrollToBottom(animated: true);
            Future<void>.delayed(const Duration(milliseconds: 160), () {
              if (mounted) _scrollToBottom(animated: true);
            });
          }
        }
 
        final activeExpire = _expireOverride ?? widget.store.defaultExpireHours;
 
        return Scaffold(
          appBar: AppBar(
            title: _searching
                ? TextField(
                    controller: _searchCtrl,
                    autofocus: true,
                    decoration: const InputDecoration(
                      hintText: 'トーク内を全文検索...',
                      border: InputBorder.none,
                    ),
                    onChanged: (_) => setState(() {}),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(group.name, style: const TextStyle(fontSize: 16)),
                      Text(statusLine, style: const TextStyle(fontSize: 11)),
                    ],
                  ),
            actions: <Widget>[
              IconButton(
                tooltip: '全文検索',
                icon: Icon(_searching ? Icons.close : Icons.search),
                onPressed: () {
                  setState(() {
                    _searching = !_searching;
                    if (!_searching) _searchCtrl.clear();
                  });
                },
              ),
              IconButton(
                tooltip: 'メンバー追加・削除',
                icon: const Icon(Icons.group_add),
                onPressed: () => _openMemberManager(group),
              ),
              IconButton(
                tooltip: 'ミュート・カスタム着信音',
                icon: Icon(group.muted ? Icons.notifications_off : Icons.tune),
                onPressed: () => _openTalkSettings(group),
              ),
            ],
          ),
          body: Column(
            children: <Widget>[
              if (widget.store.uploadProgress != null)
                Container(
                  color: const Color(0xFFE8F5E9),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        '送信中: ${widget.store.uploadingFileName ?? "ファイル"} (${((widget.store.uploadProgress ?? 0) * 100).toStringAsFixed(0)}%)',
                        style: const TextStyle(fontSize: 12),
                      ),
                      const SizedBox(height: 4),
                      LinearProgressIndicator(value: widget.store.uploadProgress),
                    ],
                  ),
                ),
              if (pinned != null)
                Material(
                  color: const Color(0xFFFFF8E1),
                  child: ListTile(
                    dense: true,
                    leading: const Icon(Icons.push_pin, size: 18),
                    title: Text(pinned.text, maxLines: 1, overflow: TextOverflow.ellipsis),
                    trailing: IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => widget.store.togglePin(group, null),
                    ),
                  ),
                ),
              if (group.scheduledMessages.isNotEmpty)
                InkWell(
                  onTap: () => _openScheduledListSheet(group),
                  child: Container(
                    width: double.infinity,
                    color: const Color(0xFFE3F2FD),
                    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                    child: Row(
                      children: <Widget>[
                        const Icon(Icons.schedule_send, size: 15, color: Color(0xFF1565C0)),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '予約送信待機中: ${group.scheduledMessages.length}件（タップして日時確認・取消）',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
                          ),
                        ),
                        const Icon(Icons.chevron_right, size: 16),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  controller: _scrollCtrl,
                  padding: const EdgeInsets.all(12),
                  itemCount: visibleMessages.length,
                  itemBuilder: (_, int i) {
                    final m = visibleMessages[i];
                    final isMe = m.sender == widget.store.myName;
                    return Align(
                      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
                      child: GestureDetector(
                        onLongPress: () => _openMessageActions(group, m),
                        child: Container(
                          margin: const EdgeInsets.only(bottom: 10),
                          padding: const EdgeInsets.all(10),
                          constraints: const BoxConstraints(maxWidth: 300),
                          decoration: BoxDecoration(
                            color: m.deletedForAll
                                ? const Color(0xFFEEEEEE)
                                : isMe
                                    ? const Color(0xFFDCF8C6)
                                    : const Color(0xFFF3F4F6),
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Row(
                                mainAxisSize: MainAxisSize.min,
                                children: <Widget>[
                                  Text(m.sender,
                                      style: const TextStyle(
                                          fontSize: 11, fontWeight: FontWeight.bold)),
                                  if (m.silent)
                                    const Padding(
                                      padding: EdgeInsets.only(left: 4),
                                      child: Icon(Icons.notifications_paused, size: 13),
                                    ),
                                  if (m.forwardedFrom != null)
                                    Text(' ・転送(${m.forwardedFrom})',
                                        style: const TextStyle(
                                            fontSize: 10, color: Colors.black54)),
                                ],
                              ),
                              if (m.replyPreview != null)
                                Container(
                                  margin: const EdgeInsets.symmetric(vertical: 4),
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: const Color(0x14000000),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(m.replyPreview!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(fontSize: 11)),
                                ),
                              _buildMessageBody(m),
                              if (m.poll != null && !m.deletedForAll) ...<Widget>[
                                const SizedBox(height: 6),
                                for (var idx = 0; idx < m.poll!.options.length; idx++)
                                  Padding(
                                    padding: const EdgeInsets.only(bottom: 4),
                                    child: OutlinedButton(
                                      style: OutlinedButton.styleFrom(
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 10, vertical: 4),
                                      ),
                                      onPressed: () =>
                                          widget.store.votePoll(group.id, m.id, idx),
                                      child: Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        children: <Widget>[
                                          Expanded(child: Text(m.poll!.options[idx])),
                                          Text(
                                            '${(m.poll!.votes[idx.toString()] ?? const <String>[]).length}票',
                                          ),
                                        ],
                                      ),
                                    ),
                                  ),
                                Align(
                                  alignment: Alignment.centerRight,
                                  child: TextButton.icon(
                                    style: TextButton.styleFrom(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 8,
                                        vertical: 2,
                                      ),
                                      visualDensity: VisualDensity.compact,
                                    ),
                                    onPressed: () => _exportPollToCsv(group, m),
                                    icon: const Icon(
                                      Icons.table_chart_outlined,
                                      size: 16,
                                    ),
                                    label: const Text(
                                      '結果をスプレッドシート(CSV)で保存',
                                      style: TextStyle(fontSize: 12),
                                    ),
                                  ),
                                ),
                              ],
                              if (m.reactions.isNotEmpty)
                                Padding(
                                  padding: const EdgeInsets.only(top: 4),
                                  child: Wrap(
                                    spacing: 4,
                                    children: m.reactions.entries
                                        .map(
                                          (e) => Chip(
                                            visualDensity: VisualDensity.compact,
                                            label: Text('${e.key} ${e.value.length}'),
                                          ),
                                        )
                                        .toList(),
                                  ),
                                ),
                              const SizedBox(height: 3),
                              Wrap(
                                spacing: 6,
                                children: <Widget>[
                                  Text(
                                    '${m.createdAt.hour.toString().padLeft(2, '0')}:${m.createdAt.minute.toString().padLeft(2, '0')}',
                                    style: const TextStyle(
                                        fontSize: 10, color: Colors.black54),
                                  ),
                                  if (m.edited)
                                    const Text('(編集済)',
                                        style: TextStyle(
                                            fontSize: 10, color: Colors.black54)),
                                  if (((widget.store.cloud.uid != null &&
                                              m.senderId ==
                                                  widget.store.cloud.uid) ||
                                          ((m.senderId == null ||
                                                  m.senderId!.isEmpty) &&
                                              m.sender ==
                                                  widget.store.myName)) &&
                                      m.readBy
                                          .where((String r) =>
                                              r.isNotEmpty &&
                                              r != m.sender &&
                                              (m.senderId == null ||
                                                  r != m.senderId))
                                          .toSet()
                                          .isNotEmpty)
                                    Text(
                                      group.members.length <= 2
                                          ? '既読'
                                          : '既読 ${m.readBy.where((String r) => r.isNotEmpty && r != m.sender && (m.senderId == null || r != m.senderId)).toSet().length}',
                                      style: const TextStyle(
                                          fontSize: 10, color: Colors.black54),
                                    ),
                                  if (m.expiresAt != null)
                                    Text('⏱ ${_remainingText(m.expiresAt!)}',
                                        style: const TextStyle(
                                            fontSize: 10, color: Colors.deepOrange)),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (_replyTarget != null)
                Container(
                  color: const Color(0xFFECEFF1),
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          '返信先 (${_replyTarget!.sender}): ${_replyTarget!.text}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () => setState(() => _replyTarget = null),
                      ),
                    ],
                  ),
                ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: Row(
                  children: <Widget>[
                    ActionChip(
                      avatar: const Icon(Icons.timer, size: 16),
                      label: Text('消去: ${formatExpireLabel(activeExpire)}'),
                      onPressed: () {
                        final idx = expireChoices.indexOf(activeExpire);
                        setState(() => _expireOverride =
                            expireChoices[(idx + 1) % expireChoices.length]);
                      },
                    ),
                    const SizedBox(width: 6),
                    FilterChip(
                      label: const Text('サイレント'),
                      selected: _silentMode,
                      onSelected: (bool v) => setState(() => _silentMode = v),
                    ),
                    const SizedBox(width: 6),
                    ActionChip(
                      avatar: const Icon(Icons.emoji_emotions, size: 16),
                      label: const Text('スタンプ'),
                      onPressed: _openStampPicker,
                    ),
                    const SizedBox(width: 6),
                    ActionChip(
                      avatar: const Icon(Icons.alternate_email, size: 16),
                      label: const Text('メンション'),
                      onPressed: () => _openMentionPicker(group),
                    ),
                    const SizedBox(width: 6),
                    ActionChip(
                      avatar: const Icon(Icons.poll, size: 16),
                      label: const Text('投票'),
                      onPressed: _openPollDialog,
                    ),
                    const SizedBox(width: 6),
                    ActionChip(
                      avatar: const Icon(Icons.schedule_send, size: 16),
                      label: const Text('予約'),
                      onPressed: _openSchedulePicker,
                    ),
                  ],
                ),
              ),
              SafeArea(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(6, 2, 8, 8),
                  child: Row(
                    children: <Widget>[
                      IconButton(
                        tooltip: '写真・1回表示・軽量動画・無制限ファイル',
                        icon: const Icon(Icons.add_circle_outline),
                        onPressed: _openAttachmentSheet,
                      ),
                      IconButton(
                        tooltip: _recording ? '録音停止して送信' : 'ボイス録音開始',
                        icon: Icon(
                          _recording ? Icons.stop_circle : Icons.mic,
                          color: _recording ? Colors.red : null,
                        ),
                        onPressed: _toggleVoiceRecord,
                      ),
                      Expanded(
                        child: TextField(
                          controller: _inputCtrl,
                          decoration: InputDecoration(
                            hintText: _recording ? '録音中...マイクボタンで送信' : 'メッセージを入力',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                          onChanged: (String value) {
                            widget.store.updateDraft(group.id, value);
                            _setLocalTyping(group.id, value.trim().isNotEmpty);
                          },
                          onSubmitted: (_) => _sendNow(),
                        ),
                      ),
                      const SizedBox(width: 6),
                      IconButton.filled(
                        onPressed: () => _sendNow(),
                        icon: const Icon(Icons.send),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
 
class _VideoPlayerDialog extends StatefulWidget {
  const _VideoPlayerDialog({required this.media});
  final MediaAttachment media;
 
  @override
  State<_VideoPlayerDialog> createState() => _VideoPlayerDialogState();
}
 
class _VideoPlayerDialogState extends State<_VideoPlayerDialog> {
  VideoPlayerController? _controller;
 
  @override
  void initState() {
    super.initState();
    _init();
  }
 
  Future<void> _init() async {
    try {
      if (widget.media.localPath != null &&
          File(widget.media.localPath!).existsSync()) {
        _controller = VideoPlayerController.file(File(widget.media.localPath!));
      } else if (widget.media.remoteUrl != null) {
        _controller = VideoPlayerController.networkUrl(
          Uri.parse(widget.media.remoteUrl!),
        );
      }
      await _controller?.initialize();
      await _controller?.play();
      if (mounted) setState(() {});
    } catch (e, s) {
      ErrorGuard.record('動画再生エラー: $e', s);
    }
  }
 
  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }
 
  @override
  Widget build(BuildContext context) {
    final c = _controller;
    return AlertDialog(
      title: Text(widget.media.fileName, overflow: TextOverflow.ellipsis),
      content: c != null && c.value.isInitialized
          ? AspectRatio(aspectRatio: c.value.aspectRatio, child: VideoPlayer(c))
          : const SizedBox(
              height: 160,
              child: Center(child: CircularProgressIndicator()),
            ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('閉じる'),
        ),
      ],
    );
  }
}
