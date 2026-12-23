import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiosk_satellite/managers/wake_word/wake_diagnostics.dart';
import 'package:kiosk_satellite/ui/wake_waveform.dart';

Uint8List _pcm(List<int> samples) =>
    Uint8List.view(Int16List.fromList(samples).buffer);

void main() {
  late Directory tmp;
  late WakeWordDiagnostics diagnostics;

  setUp(() async {
    tmp = Directory.systemTemp.createTempSync('wake_waveform_');
    diagnostics = WakeWordDiagnostics(
      directory: () async => Directory('${tmp.path}/diag'),
    );
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  /// A 2 s clip.
  Future<WakeActivation> save(
    WidgetTester tester, {
    WakeClipMarks? marks,
  }) async {
    final a = await tester.runAsync(
      () => diagnostics.record(
        wakeWord: 'Alexa',
        engine: 'microWakeWord',
        pcm: _pcm([for (var i = 0; i < 32000; i++) i.isEven ? 8000 : -8000]),
        marks: marks,
      ),
    );
    return a!;
  }

  Future<void> show(
    WidgetTester tester,
    WakeActivation a, {
    ValueListenable<int?>? playhead,
    void Function(int fromMs, int? toMs)? onPlay,
  }) async {
    // The clip is read from disk on the real event loop, so the widget that
    // asks for it is built inside it too.
    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: WakeWaveform(
                activation: a,
                diagnostics: diagnostics,
                playhead: playhead,
                onPlay: onPlay,
              ),
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();
  }

  /// The messages of the strips that can be pointed at, by what they say
  /// they do when clicked.
  List<String> messages(WidgetTester tester, String click) => tester
      .widgetList<Tooltip>(find.byType(Tooltip))
      .map((t) => t.message!)
      .where((m) => m.contains(click))
      .toList();

  Finder strip(String start, String click) => find.byWidgetPredicate(
    (w) =>
        w is Tooltip &&
        w.message!.startsWith(start) &&
        w.message!.contains(click),
  );

  /// What a cut at the detection looks like: the model, then Home Assistant.
  const cutAtDetection = WakeClipMarks(
    detectedMs: 1500,
    trimMs: 1500,
    trimAligned: false,
    streamMs: 1512,
    sentFromMs: 1500,
  );

  /// The buffer lost 200 ms between the detection and the first sample sent.
  const lossy = WakeClipMarks(
    detectedMs: 1500,
    trimMs: 1500,
    trimAligned: false,
    streamMs: 1700,
    sentFromMs: 1700,
  );

  testWidgets('titles say what, how long and where', (tester) async {
    await show(tester, await save(tester, marks: cutAtDetection));

    expect(
      find.text('Wake word model only - 1.50s (0.00s-1.50s)'),
      findsOneWidget,
    );
    expect(
      find.text('Home Assistant only - 0.50s (1.50s-2.00s)'),
      findsOneWidget,
    );
    expect(find.textContaining('Dropped'), findsNothing);
    expect(find.textContaining('Both'), findsNothing);
    expect(find.text('2.00 s'), findsOneWidget, reason: 'the clip length');
    expect(find.byType(CustomPaint), findsWidgets);
  });

  testWidgets('a stretch both got and a stretch that was dropped are named', (
    tester,
  ) async {
    await show(
      tester,
      await save(
        tester,
        marks: const WakeClipMarks(
          detectedMs: 1500,
          trimMs: 1200,
          trimAligned: true,
          streamMs: 1500,
          sentFromMs: 1200,
        ),
      ),
    );
    expect(
      find.text('Wake word model only - 1.20s (0.00s-1.20s)'),
      findsOneWidget,
    );
    expect(find.text('Both - 0.30s (1.20s-1.50s)'), findsOneWidget);

    await show(tester, await save(tester, marks: lossy));
    expect(find.text('Dropped - 0.20s (1.50s-1.70s)'), findsOneWidget);
    expect(
      find.text('Home Assistant only - 0.30s (1.70s-2.00s)'),
      findsOneWidget,
    );
  });

  testWidgets('the detection the app processed has a line of its own', (
    tester,
  ) async {
    final played = <(int, int?)>[];
    await show(
      tester,
      await save(tester, marks: lossy),
      onPlay: (from, to) => played.add((from, to)),
    );

    expect(
      find.text('Processed detection from model - 1.50s'),
      findsOneWidget,
      reason: 'in the key',
    );
    final tip = messages(tester, 'Click to play from here.').single;
    expect(tip, startsWith('Processed detection from model - 1.50s'));
    expect(tip, contains('the further behind the microphone the model was'));

    await tester.tap(
      strip('Processed detection from model', 'Click to play from here.'),
    );
    expect(played, [(1500, null)], reason: 'from the line to the end');
  });

  testWidgets('a turn that never opened its stream says nothing was sent', (
    tester,
  ) async {
    await show(
      tester,
      await save(
        tester,
        marks: const WakeClipMarks(
          detectedMs: 1500,
          trimMs: 1200,
          trimAligned: true,
        ),
      ),
    );

    expect(
      find.text('Wake word model only - 1.50s (0.00s-1.50s)'),
      findsOneWidget,
    );
    expect(find.textContaining('Home Assistant only'), findsNothing);
    expect(
      find.text(
        'The voice request never started, so nothing was sent to Home '
        'Assistant.',
      ),
      findsOneWidget,
    );
  });

  testWidgets('a clip without marks is just the waveform', (tester) async {
    final a = await save(tester);
    await show(tester, a);

    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.textContaining('Processed detection'), findsNothing);
    expect(find.textContaining('Wake word model'), findsNothing);
    expect(find.byType(CustomPaint), findsWidgets);
  });

  testWidgets('an engine that cannot tell says why the model part runs to '
      'the detection', (tester) async {
    await show(tester, await save(tester, marks: lossy));

    final model = messages(
      tester,
      'Click to play this part.',
    ).singleWhere((m) => m.startsWith('Wake word model only'));
    expect(model, contains('Only the wake word model heard this.'));
    expect(
      model,
      contains(
        "can't tell exactly where the wake word ended, so this runs up to "
        'the point it was detected.',
      ),
    );
    expect(
      messages(
        tester,
        'Click to play this part.',
      ).singleWhere((m) => m.startsWith('Dropped')),
      contains('this had already dropped out of it'),
    );
  });

  testWidgets('an engine that can tell says it runs up to the end of the '
      'word', (tester) async {
    await show(
      tester,
      await save(
        tester,
        marks: const WakeClipMarks(
          detectedMs: 1500,
          trimMs: 1200,
          trimAligned: true,
          streamMs: 1500,
          sentFromMs: 1200,
        ),
      ),
    );

    final model = messages(
      tester,
      'Click to play this part.',
    ).firstWhere((m) => m.startsWith('Wake word model only'));
    expect(model, contains('It runs up to where the wake word ended.'));
    expect(model, isNot(contains("can't tell")));
  });

  testWidgets('clicking a part, or its legend entry, plays just that part', (
    tester,
  ) async {
    final played = <(int, int?)>[];
    await show(
      tester,
      await save(tester, marks: lossy),
      onPlay: (from, to) => played.add((from, to)),
    );

    await tester.tap(strip('Home Assistant only', 'Click to play this part.'));
    expect(played, [(1700, 2000)]);

    await tester.tap(find.text('Dropped - 0.20s (1.50s-1.70s)'));
    expect(played, [(1700, 2000), (1500, 1700)], reason: 'ends where it ends');
  });

  testWidgets('the time reads out while the clip plays, and not after', (
    tester,
  ) async {
    final playhead = ValueNotifier<int?>(null);
    addTearDown(playhead.dispose);
    await show(tester, await save(tester, marks: lossy), playhead: playhead);
    expect(find.textContaining(' / 2.00 s'), findsNothing);

    playhead.value = 1000;
    await tester.pump();
    expect(find.text('1.00 s / 2.00 s'), findsOneWidget);

    playhead.value = 1500;
    await tester.pump();
    expect(find.text('1.50 s / 2.00 s'), findsOneWidget);

    playhead.value = null;
    await tester.pump();
    expect(find.textContaining(' / 2.00 s'), findsNothing);
  });

  testWidgets('a clip that is gone says so', (tester) async {
    final a = await save(tester);
    await tester.runAsync(diagnostics.clear);
    await show(tester, a);

    expect(find.text('The clip is gone.'), findsOneWidget);
  });
}
