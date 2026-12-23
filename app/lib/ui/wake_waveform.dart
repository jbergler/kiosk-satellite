import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../l10n/messages.dart';
import '../managers/wake_word/pcm16.dart';
import '../managers/wake_word/wake_diagnostics.dart';

/// The waveform of a saved clip, tinted by who got each stretch of it: the
/// wake word model (up to where it fired), Home Assistant (from where
/// sending began), both, or neither because the buffer had already lost it.
/// A dashed line marks when the app processed the model's detection. A clip
/// with no marks (a near miss, the stop word) is just the waveform.
///
/// Pointing at a stretch or the line (or long-pressing it) says what it is.
/// Tapping a stretch asks [onPlay] to play just that stretch, and tapping
/// the line to play from there to the end, so what the cut did can be heard.
/// [playhead], the milliseconds into the clip being played or null, draws a
/// line that runs along the waveform with the time beside it.
class WakeWaveform extends StatefulWidget {
  const WakeWaveform({
    super.key,
    required this.activation,
    required this.diagnostics,
    this.playhead,
    this.onPlay,
  });

  final WakeActivation activation;
  final WakeWordDiagnostics diagnostics;
  final ValueListenable<int?>? playhead;

  /// Play from [fromMs] into the clip, up to [toMs] or to the end when null.
  final void Function(int fromMs, int? toMs)? onPlay;

  @override
  State<WakeWaveform> createState() => _WakeWaveformState();
}

/// Nothing is playing: what a waveform with no [WakeWaveform.playhead] shows.
final _idle = ValueNotifier<int?>(null);

class _WakeWaveformState extends State<WakeWaveform> {
  late final Future<Uint8List?> _pcm = widget.diagnostics.clipPcm(
    widget.activation.id,
  );

  int _peaksWidth = 0;
  List<double> _peaks = const [];

  /// The stretch under the pointer, which gets an outline.
  WakeClipRegion? _hot;

  List<double> _peaksFor(Uint8List pcm, int width) {
    if (width != _peaksWidth) {
      _peaksWidth = width;
      _peaks = pcm16Peaks(pcm, width);
    }
    return _peaks;
  }

  String _name(BuildContext context, WakeClipRegionKind kind) =>
      voiceText(context, switch (kind) {
        WakeClipRegionKind.model => 'Wake word model only',
        WakeClipRegionKind.both => 'Both',
        WakeClipRegionKind.sent => 'Home Assistant only',
        WakeClipRegionKind.dropped => 'Dropped',
      });

  /// "Wake word model only - 0.77s (0.00s-0.77s)": what it is, how long, and
  /// where in the clip.
  String _title(BuildContext context, WakeClipRegion r) =>
      '${_name(context, r.kind)} - ${_secs(r.toMs - r.fromMs)} '
      '(${_secs(r.fromMs)}-${_secs(r.toMs)})';

  String _describe(
    BuildContext context,
    WakeClipRegion region,
    WakeClipMarks marks,
  ) {
    String t(String s) => voiceText(context, s);
    switch (region.kind) {
      case WakeClipRegionKind.model:
        return marks.trimAligned
            ? t(
                'Only the wake word model heard this. It runs up to where the '
                'wake word ended.',
              )
            : t(
                'Only the wake word model heard this. This engine can\'t tell '
                'exactly where the wake word ended, so this runs up to the '
                'point it was detected.',
              );
      case WakeClipRegionKind.both:
        return t('Heard by the wake word model and sent to Home Assistant.');
      case WakeClipRegionKind.sent:
        return t('Sent to Home Assistant.');
      case WakeClipRegionKind.dropped:
        return t(
          'This should have been sent to Home Assistant, but never was. The '
          'app only keeps a short buffer of recent audio while it connects, '
          'and this had already dropped out of it.',
        );
    }
  }

  String _detectionTitle(BuildContext context, WakeClipMarks marks) =>
      '${voiceText(context, 'Processed detection from model')} - '
      '${_secs(marks.detectedMs)}';

  String _detectionDescription(BuildContext context) => voiceText(
    context,
    'The app received the detection from the wake word model. The further '
    "this is after the end of the model's part, the further behind the "
    'microphone the model was running.',
  );

  @override
  Widget build(BuildContext context) {
    final a = widget.activation;
    final theme = Theme.of(context);
    final marks = a.marks;
    final colors = _RegionColors(theme.colorScheme);
    final regions = marks == null
        ? const <WakeClipRegion>[]
        : marks.regions(a.durationMs);
    final head = widget.playhead ?? _idle;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: FutureBuilder<Uint8List?>(
        future: _pcm,
        builder: (context, snapshot) {
          final pcm = snapshot.data;
          if (snapshot.connectionState != ConnectionState.done) {
            return const SizedBox(
              height: 96,
              child: Center(child: CircularProgressIndicator()),
            );
          }
          if (pcm == null) {
            return Text(
              voiceText(context, 'The clip is gone.'),
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant),
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 96,
                child: LayoutBuilder(
                  builder: (context, box) {
                    final width = box.maxWidth;
                    final peaks = _peaksFor(pcm, width.floor());
                    double x(int ms) =>
                        (ms / a.durationMs).clamp(0.0, 1.0) * width;
                    return Stack(
                      children: [
                        Positioned.fill(
                          child: CustomPaint(
                            painter: _WavePainter(
                              peaks: peaks,
                              durationMs: a.durationMs,
                              regions: regions,
                              detectedMs: marks?.detectedMs,
                              hot: _hot,
                              colors: colors,
                              playhead: head,
                              wave: theme.colorScheme.onSurface,
                              grid: theme.colorScheme.outlineVariant,
                            ),
                          ),
                        ),
                        if (a.durationMs > 0 && marks != null) ...[
                          for (final region in regions)
                            Positioned(
                              left: x(region.fromMs),
                              width: math.max(
                                1.0,
                                x(region.toMs) - x(region.fromMs),
                              ),
                              top: 0,
                              bottom: 0,
                              child: _regionTarget(context, region, marks),
                            ),
                          // After the regions, so the line is the one pointed
                          // at where it crosses one.
                          Positioned(
                            left: (x(marks.detectedMs) - 8)
                                .clamp(0.0, math.max(0.0, width - 16))
                                .toDouble(),
                            width: 16,
                            top: 0,
                            bottom: 0,
                            child: _detectionTarget(context, marks),
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
              const SizedBox(height: 4),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('0 s', style: _small(theme)),
                  ValueListenableBuilder<int?>(
                    valueListenable: head,
                    builder: (context, ms, _) => Text(
                      ms == null
                          ? ''
                          : '${_seconds(ms)} / ${_seconds(a.durationMs)}',
                      style: theme.textTheme.bodySmall,
                    ),
                  ),
                  Text(_seconds(a.durationMs), style: _small(theme)),
                ],
              ),
              if (marks != null) ...[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 16,
                  runSpacing: 4,
                  children: [
                    for (final region in regions)
                      Tooltip(
                        message: _describe(context, region, marks),
                        constraints: const BoxConstraints(maxWidth: 300),
                        child: InkWell(
                          onTap: () =>
                              widget.onPlay?.call(region.fromMs, region.toMs),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              _swatch(colors, region.kind),
                              const SizedBox(width: 6),
                              Text(
                                _title(context, region),
                                style: theme.textTheme.bodySmall,
                              ),
                            ],
                          ),
                        ),
                      ),
                    Tooltip(
                      message: _detectionDescription(context),
                      constraints: const BoxConstraints(maxWidth: 300),
                      child: InkWell(
                        onTap: () =>
                            widget.onPlay?.call(marks.detectedMs, null),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 12,
                              height: 3,
                              color: colors.detection,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              _detectionTitle(context, marks),
                              style: theme.textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                if (marks.sentFromMs == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(
                      voiceText(
                        context,
                        'The voice request never started, so nothing was sent '
                        'to Home Assistant.',
                      ),
                      style: _small(theme),
                    ),
                  ),
              ],
            ],
          );
        },
      ),
    );
  }

  /// What to point at for one [region]: a strip over it that says what it is
  /// and plays just that stretch.
  Widget _regionTarget(
    BuildContext context,
    WakeClipRegion region,
    WakeClipMarks marks,
  ) {
    final message = [
      _title(context, region),
      _describe(context, region, marks),
      voiceText(context, 'Click to play this part.'),
    ].join('\n\n');
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hot = region),
      onExit: (_) => setState(() => _hot = null),
      child: Tooltip(
        message: message,
        constraints: const BoxConstraints(maxWidth: 300),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onPlay?.call(region.fromMs, region.toMs),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  /// The strip over the detection line: says what the line is and plays from
  /// there to the end.
  Widget _detectionTarget(BuildContext context, WakeClipMarks marks) {
    final message = [
      _detectionTitle(context, marks),
      _detectionDescription(context),
      voiceText(context, 'Click to play from here.'),
    ].join('\n\n');
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: Tooltip(
        message: message,
        constraints: const BoxConstraints(maxWidth: 300),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => widget.onPlay?.call(marks.detectedMs, null),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  Widget _swatch(_RegionColors colors, WakeClipRegionKind kind) {
    final fills = colors.fills(kind);
    return SizedBox(
      width: 12,
      height: 12,
      child: kind == WakeClipRegionKind.dropped
          ? CustomPaint(painter: _HatchPainter(colors.dropped))
          : Row(
              children: [
                for (final c in fills)
                  Expanded(child: ColoredBox(color: c.withValues(alpha: 0.7))),
              ],
            ),
    );
  }

  TextStyle _small(ThemeData theme) => theme.textTheme.bodySmall!.copyWith(
    color: theme.colorScheme.onSurfaceVariant,
  );
}

String _seconds(int ms) => '${(ms / 1000).toStringAsFixed(2)} s';

/// "0.77s": a time or length with no space, for a title.
String _secs(int ms) => '${(ms / 1000).toStringAsFixed(2)}s';

/// Diagonal stripes in [color], for a stretch that was lost: told apart from
/// the flat tints by pattern as well as by colour.
void _hatch(Canvas canvas, Rect rect, Color color) {
  canvas.save();
  canvas.clipRect(rect);
  final paint = Paint()
    ..color = color
    ..strokeWidth = 2;
  for (var x = rect.left - rect.height; x < rect.right; x += 6) {
    canvas.drawLine(
      Offset(x, rect.bottom),
      Offset(x + rect.height, rect.top),
      paint,
    );
  }
  canvas.restore();
}

class _HatchPainter extends CustomPainter {
  _HatchPainter(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) =>
      _hatch(canvas, Offset.zero & size, color.withValues(alpha: 0.8));

  @override
  bool shouldRepaint(_HatchPainter old) => old.color != color;
}

class _RegionColors {
  _RegionColors(ColorScheme scheme)
    // Fixed hues, not the theme's: the model's blue and the grey of what was
    // lost have to stay apart whatever the theme.
    : model = const Color(0xFF2F80ED),
      sent = const Color(0xFF27AE60),
      dropped = const Color(0xFF7A7A7A),
      detection = scheme.error;

  final Color model;
  final Color sent;
  final Color dropped;
  final Color detection;

  /// What a stretch of [kind] is filled with, one colour for each who got it.
  List<Color> fills(WakeClipRegionKind kind) => switch (kind) {
    WakeClipRegionKind.model => [model],
    WakeClipRegionKind.both => [model, sent],
    WakeClipRegionKind.sent => [sent],
    WakeClipRegionKind.dropped => [dropped],
  };
}

class _WavePainter extends CustomPainter {
  _WavePainter({
    required this.peaks,
    required this.durationMs,
    required this.regions,
    required this.detectedMs,
    required this.hot,
    required this.colors,
    required this.playhead,
    required this.wave,
    required this.grid,
  }) : super(repaint: playhead);

  final List<double> peaks;
  final int durationMs;
  final List<WakeClipRegion> regions;
  final int? detectedMs;
  final WakeClipRegion? hot;
  final _RegionColors colors;
  final ValueListenable<int?> playhead;
  final Color wave;
  final Color grid;

  @override
  void paint(Canvas canvas, Size size) {
    if (durationMs <= 0 || peaks.isEmpty) return;
    final mid = size.height / 2;
    double x(int ms) => (ms / durationMs).clamp(0.0, 1.0) * size.width;

    // The tint under the waveform: a stretch both got is both colours.
    for (final region in regions) {
      final rect = Rect.fromLTRB(
        x(region.fromMs),
        0,
        x(region.toMs),
        size.height,
      );
      final lit = region == hot;
      if (region.kind == WakeClipRegionKind.dropped) {
        canvas.drawRect(
          rect,
          Paint()..color = colors.dropped.withValues(alpha: lit ? 0.3 : 0.12),
        );
        _hatch(canvas, rect, colors.dropped.withValues(alpha: lit ? 0.6 : 0.4));
        continue;
      }
      for (final c in colors.fills(region.kind)) {
        canvas.drawRect(
          rect,
          Paint()..color = c.withValues(alpha: lit ? 0.45 : 0.3),
        );
      }
    }

    canvas.drawLine(
      Offset(0, mid),
      Offset(size.width, mid),
      Paint()
        ..color = grid
        ..strokeWidth = 1,
    );

    final bars = Paint()
      ..color = wave
      ..strokeWidth = 1;
    for (var i = 0; i < peaks.length; i++) {
      // Square root: speech sits low on a linear scale and would vanish.
      final h = math.sqrt(peaks[i]) * (mid - 2);
      final px = i + 0.5;
      canvas.drawLine(Offset(px, mid - h), Offset(px, mid + h + 1), bars);
    }

    // When the app processed the model's detection.
    final detected = detectedMs;
    if (detected != null) {
      final paint = Paint()
        ..color = colors.detection
        ..strokeWidth = 2;
      final px = x(detected);
      for (var y = 0.0; y < size.height; y += 8) {
        canvas.drawLine(Offset(px, y), Offset(px, y + 4), paint);
      }
    }

    final playing = playhead.value;
    if (playing != null) {
      canvas.drawLine(
        Offset(x(playing), 0),
        Offset(x(playing), size.height),
        Paint()
          ..color = wave
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(_WavePainter old) =>
      old.peaks != peaks ||
      old.durationMs != durationMs ||
      !listEquals(old.regions, regions) ||
      old.detectedMs != detectedMs ||
      old.hot != hot ||
      old.wave != wave;
}
