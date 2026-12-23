import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../app_container.dart';
import '../core/locale_dates.dart';
import '../l10n/messages.dart';
import '../managers/wake_word/wake_diagnostics.dart';
import 'kit.dart';
import 'toast.dart';
import 'wake_audio_player.dart';
import 'wake_waveform.dart';

/// The activations and near misses wake word diagnostics saved, as two
/// groups, newest first, the stop word's among them marked as such, each row
/// with its scores, the clip's levels and a
/// button that plays the clip on the kiosk. One player for both, so two
/// clips never play over each other. Sits under the switch on the Wake word
/// diagnostics page; the remote admin draws the same groups from
/// getWakeWordActivations.
class WakeDiagnosticsLists extends StatefulWidget {
  const WakeDiagnosticsLists({super.key, required this.container});

  final AppContainer container;

  @override
  State<WakeDiagnosticsLists> createState() => _WakeDiagnosticsListsState();
}

class _WakeDiagnosticsListsState extends State<WakeDiagnosticsLists>
    with SingleTickerProviderStateMixin {
  late final WakeAudioPlayer _player = WakeAudioPlayer(widget.container);

  /// Activations whose waveform is open.
  final _waveforms = <String>{};

  /// Milliseconds into the clip that is playing, once a frame while one is.
  /// The waveform of the playing clip draws it; the others are not given it.
  final _playhead = ValueNotifier<int?>(null);
  late final Ticker _ticker = createTicker(
    (_) => _playhead.value = _player.elapsed?.inMilliseconds,
  );

  WakeWordDiagnostics get _diagnostics => widget.container.wakeWord.diagnostics;

  @override
  void initState() {
    super.initState();
    _player.addListener(_followPlayer);
  }

  @override
  void dispose() {
    _player.removeListener(_followPlayer);
    _ticker.dispose();
    _playhead.dispose();
    _player.dispose();
    super.dispose();
  }

  void _followPlayer() {
    if (_player.playing != null) {
      if (!_ticker.isActive) _ticker.start();
    } else {
      if (_ticker.isActive) _ticker.stop();
      _playhead.value = null;
    }
  }

  Future<void> _toggle(WakeActivation a) async {
    if (_player.playing == a.id) {
      await _player.stop();
      return;
    }
    final file = await _diagnostics.clip(a.id);
    final ok = file != null && await _player.play(a.id, file: file);
    if (!ok) _couldNotPlay();
  }

  /// Play [a] from [fromMs] into the clip to [toMs], or to the end: what a
  /// click on a part of the waveform asks for.
  Future<void> _playRange(WakeActivation a, int fromMs, int? toMs) async {
    final pcm = await _diagnostics.clipPcm(a.id);
    if (pcm == null) return _couldNotPlay();
    // Whole samples: 16 of them to the millisecond, two bytes each.
    int bytes(int ms) => math.min(ms * 32, pcm.length) & ~1;
    final ok = await _player.play(
      a.id,
      pcm: Uint8List.sublistView(
        pcm,
        bytes(fromMs),
        toMs == null ? pcm.length & ~1 : bytes(toMs),
      ),
      from: Duration(milliseconds: fromMs),
    );
    if (!ok) _couldNotPlay();
  }

  void _couldNotPlay() {
    if (!mounted) return;
    showToast(
      context,
      title: voiceText(context, 'Could not play the sound.'),
      kind: ToastKind.error,
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_diagnostics, _player]),
    builder: (context, _) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ..._group(
          context,
          'Activations',
          _diagnostics.activations,
          'No wake word activations recorded yet.',
        ),
        ..._group(
          context,
          'Near misses',
          _diagnostics.nearMisses,
          'No near misses recorded yet.',
        ),
      ],
    ),
  );

  List<Widget> _group(
    BuildContext context,
    String title,
    List<WakeActivation> entries,
    String empty,
  ) => [
    SectionHeading(voiceText(context, title)),
    SettingsCard(
      children: entries.isEmpty
          ? [HintRow(voiceText(context, empty))]
          : [
              for (final a in entries) ...[
                _row(context, a),
                if (_waveforms.contains(a.id))
                  WakeWaveform(
                    key: ValueKey(a.id),
                    activation: a,
                    diagnostics: _diagnostics,
                    playhead: _player.playing == a.id ? _playhead : null,
                    onPlay: (from, to) => _playRange(a, from, to),
                  ),
              ],
            ],
    ),
  ];

  Widget _row(BuildContext context, WakeActivation a) {
    final theme = Theme.of(context);
    final playing = _player.playing == a.id;
    final muted = theme.colorScheme.onSurfaceVariant;
    final shown = _waveforms.contains(a.id);
    return SettingsRow(
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: voiceText(context, shown ? 'Hide waveform' : 'Waveform'),
            isSelected: shown,
            onPressed: () => setState(
              () => shown ? _waveforms.remove(a.id) : _waveforms.add(a.id),
            ),
            icon: const Icon(Icons.graphic_eq_rounded),
          ),
          IconButton.filledTonal(
            tooltip: voiceText(context, playing ? 'Stop' : 'Play'),
            onPressed: () => _toggle(a),
            icon: Icon(playing ? Icons.stop_rounded : Icons.play_arrow_rounded),
          ),
        ],
      ),
      title: Text(a.wakeWord.isEmpty ? a.engine : a.wakeWord),
      subtitle: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: a.stop
                  ? '${voiceText(context, 'Stop word')} · ${shortDateTime(a.at)}'
                  : shortDateTime(a.at),
            ),
            TextSpan(text: '\n${activationStats(context, a)}'),
            if (a.clipped > 0)
              TextSpan(
                text: '  ${voiceText(context, 'Clipped')}',
                style: TextStyle(
                  color: theme.colorScheme.error,
                  fontWeight: FontWeight.w600,
                ),
              ),
            if (a.decoded != null)
              TextSpan(
                text: '\n${voiceText(context, 'Heard')} [${a.decoded}]',
                style: TextStyle(color: muted, fontFamily: 'monospace'),
              ),
          ],
        ),
      ),
      onTap: () => _toggle(a),
    );
  }
}

/// "Score 0.912 · Threshold 0.650 · Peak level -3.1 dBFS · Average level
/// -31.2 dBFS", leaving out what the engine did not report.
String activationStats(BuildContext context, WakeActivation a) {
  String db(double v) =>
      v.isFinite ? '${v.toStringAsFixed(1)} dBFS' : '-∞ dBFS';
  return [
    if (a.score != null)
      '${voiceText(context, 'Score')} ${a.score!.toStringAsFixed(3)}',
    if (a.threshold != null)
      '${voiceText(context, 'Threshold')} ${a.threshold!.toStringAsFixed(3)}',
    '${voiceText(context, 'Peak level')} ${db(a.peakDb)}',
    '${voiceText(context, 'Average level')} ${db(a.rmsDb)}',
  ].join(' · ');
}
