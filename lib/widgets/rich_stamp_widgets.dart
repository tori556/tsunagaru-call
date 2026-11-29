import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../stamp_catalog.dart';

class RichStampBubble extends StatelessWidget {
  const RichStampBubble({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final raw = text.trim();
    final matched = findStampByMessage(raw);
    if (matched != null) {
      switch (matched.type) {
        case StampMediaType.animation:
          return AnimatedStampCard(item: matched);
        case StampMediaType.gif:
          return LoopGifStampCard(item: matched);
        case StampMediaType.stampNoText:
        case StampMediaType.emoji:
          return Padding(
            padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
            child: Text(
              matched.emoji,
              style: const TextStyle(fontSize: 52, height: 1.1),
            ),
          );
        case StampMediaType.stampText:
          return _StaticTextStampCard(
            emoji: matched.emoji,
            label: matched.label,
            accent: Color(matched.colorValue),
          );
      }
    }

    final sp = raw.indexOf(' ');
    if (sp <= 0) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 6),
        child: Text(raw, style: const TextStyle(fontSize: 52, height: 1.1)),
      );
    }
    return _StaticTextStampCard(
      emoji: raw.substring(0, sp),
      label: raw.substring(sp + 1).trim(),
      accent: const Color(0xFF1B8A5A),
    );
  }
}

class _StaticTextStampCard extends StatelessWidget {
  const _StaticTextStampCard({
    required this.emoji,
    required this.label,
    required this.accent,
  });

  final String emoji;
  final String label;
  final Color accent;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: accent.withAlpha(22),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: accent.withAlpha(90)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(emoji, style: const TextStyle(fontSize: 42, height: 1.1)),
          if (label.isNotEmpty) ...<Widget>[
            const SizedBox(height: 4),
            Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.bold,
                color: accent,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class AnimatedStampCard extends StatefulWidget {
  const AnimatedStampCard({super.key, required this.item});

  final StampItem item;

  @override
  State<AnimatedStampCard> createState() => _AnimatedStampCardState();
}

class _AnimatedStampCardState extends State<AnimatedStampCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1200),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = Color(widget.item.colorValue);
    return Container(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: <Color>[accent.withAlpha(32), Colors.white],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: accent.withAlpha(130), width: 1.4),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Align(
            alignment: Alignment.topRight,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(8),
              ),
              child: const Text(
                'アニメ',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 9,
                  fontWeight: FontWeight.bold,
                ),
              ),
            ),
          ),
          AnimatedBuilder(
            animation: _ctrl,
            builder: (_, Widget? child) {
              final t = _ctrl.value * 2 * math.pi;
              double dx = 0;
              double dy = 0;
              double scale = 1.0;
              double angle = 0;
              switch (widget.item.motion) {
                case 'bounce':
                  dy = -math.sin(t).abs() * 10;
                  break;
                case 'pulse':
                  scale = 1.0 + math.sin(t) * 0.16;
                  break;
                case 'shake':
                  dx = math.sin(t * 2) * 6;
                  break;
                case 'swing':
                  angle = math.sin(t) * 0.24;
                  break;
                case 'spin':
                  angle = t;
                  break;
                case 'float':
                  dy = math.sin(t) * 6;
                  scale = 1.0 + math.cos(t) * 0.06;
                  break;
                case 'pop':
                  scale = 0.88 + math.sin(t).abs() * 0.28;
                  break;
                default:
                  dx = math.sin(t) * 4;
                  dy = math.cos(t) * 4;
                  angle = math.sin(t) * 0.14;
                  break;
              }
              return Transform.translate(
                offset: Offset(dx, dy),
                child: Transform.rotate(
                  angle: angle,
                  child: Transform.scale(scale: scale, child: child),
                ),
              );
            },
            child: Text(
              widget.item.emoji,
              style: const TextStyle(fontSize: 44, height: 1.15),
            ),
          ),
          if (widget.item.label.isNotEmpty) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              widget.item.label,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.bold,
                color: accent,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class LoopGifStampCard extends StatefulWidget {
  const LoopGifStampCard({super.key, required this.item});

  final StampItem item;

  @override
  State<LoopGifStampCard> createState() => _LoopGifStampCardState();
}

class _LoopGifStampCardState extends State<LoopGifStampCard>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    final frameCount = math.max(1, widget.item.frames.length);
    _ctrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: frameCount * widget.item.frameMs),
    )..repeat();
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final accent = Color(widget.item.colorValue);
    final frames = widget.item.frames.isNotEmpty
        ? widget.item.frames
        : <String>[widget.item.emoji];

    return AnimatedBuilder(
      animation: _ctrl,
      builder: (_, __) {
        final frameIdx = (_ctrl.value * frames.length).floor() % frames.length;
        final currentEmoji = frames[frameIdx];
        final progress = (_ctrl.value * frames.length) % 1.0;
        final popScale = 0.92 + math.sin(progress * math.pi) * 0.16;

        return Container(
          width: 148,
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: <Color>[
                accent.withAlpha(45),
                accent.withAlpha(16),
              ],
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(color: accent.withAlpha(140), width: 1.5),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: List<Widget>.generate(
                      frames.length,
                      (int i) => Container(
                        width: 6,
                        height: 6,
                        margin: const EdgeInsets.only(right: 3),
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: i == frameIdx ? accent : accent.withAlpha(60),
                        ),
                      ),
                    ),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFFD93025),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      'GIF',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 9,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 0.6,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Transform.scale(
                scale: popScale,
                child: Text(
                  currentEmoji,
                  style: const TextStyle(fontSize: 46, height: 1.15),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                widget.item.label,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.bold,
                  color: accent,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
