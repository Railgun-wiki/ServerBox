import 'package:fl_chart/fl_chart.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:server_box/core/extension/context/locale.dart' as app_locale;
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/model/server/status/status_history.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/generated/l10n/l10n.dart';
import 'package:server_box/view/page/server/chart.dart';

import '../../helpers/test_db.dart';

Widget _wrapChart(
  Widget child, {
  bool disableAnimations = false,
  double width = 320,
}) {
  return MaterialApp(
    locale: const Locale('en'),
    localizationsDelegates: app_locale.appLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: MediaQuery(
      data: MediaQueryData(disableAnimations: disableAnimations),
      child: Builder(
        builder: (context) {
          context.setLibL10n();
          app_locale.l10n = AppLocalizations.of(context)!;
          return Scaffold(
            body: SizedBox(width: width, child: child),
          );
        },
      ),
    ),
  );
}

List<Offset> _samplePathPoints(Path path, {int stepsPerMetric = 40}) {
  final points = <Offset>[];
  for (final metric in path.computeMetrics()) {
    final len = metric.length;
    if (len <= 0) continue;
    for (var i = 0; i <= stepsPerMetric; i++) {
      final tangent = metric.getTangentForOffset(len * (i / stepsPerMetric));
      if (tangent != null) points.add(tangent.position);
    }
  }
  return points;
}

void main() {
  group('buildSmoothChartPath', () {
    test('returns empty path for empty list', () {
      final path = buildSmoothChartPath(const []);
      expect(path.computeMetrics(), isEmpty);
      expect(path.getBounds(), Rect.zero);
    });

    test('single point creates zero-length contour', () {
      final path = buildSmoothChartPath(const [Offset(12, 34)]);
      final metrics = path.computeMetrics().toList();
      expect(metrics, isEmpty);
    });

    test('flat line stays strictly constant at y', () {
      final path = buildSmoothChartPath(const [
        Offset(0, 50),
        Offset(100, 50),
        Offset(200, 50),
      ]);
      final sampled = _samplePathPoints(path);
      expect(sampled, isNotEmpty);
      for (final p in sampled) {
        expect(p.dy, closeTo(50.0, 1e-6));
      }
    });

    test('horizontal-tangent cubic bezier never overshoots [50, 99, 99, 50]', () {
      // Exact sequence that fl_chart's Catmull-Rom spline overshoots (~103).
      const pts = [
        Offset(0, 50),
        Offset(50, 99),
        Offset(100, 99),
        Offset(150, 50),
      ];
      final path = buildSmoothChartPath(pts);
      final sampled = _samplePathPoints(path, stepsPerMetric: 100);
      expect(sampled, isNotEmpty);
      for (final p in sampled) {
        expect(p.dy, greaterThanOrEqualTo(50.0 - 1e-6));
        expect(p.dy, lessThanOrEqualTo(99.0 + 1e-6));
      }
    });

    test('sharp alternating spikes stay monotonic per segment', () {
      const pts = [
        Offset(0, 10),
        Offset(40, 95),
        Offset(80, 5),
        Offset(120, 90),
      ];
      for (var i = 0; i < pts.length - 1; i++) {
        final seg = buildSmoothChartPath([pts[i], pts[i + 1]]);
        final sampled = _samplePathPoints(seg, stepsPerMetric: 50);
        final lo = pts[i].dy < pts[i + 1].dy ? pts[i].dy : pts[i + 1].dy;
        final hi = pts[i].dy > pts[i + 1].dy ? pts[i].dy : pts[i + 1].dy;
        for (final p in sampled) {
          expect(p.dy, greaterThanOrEqualTo(lo - 1e-6));
          expect(p.dy, lessThanOrEqualTo(hi + 1e-6));
        }
        // Verify non-decreasing / non-increasing monotonicity along segment.
        final ascending = pts[i + 1].dy >= pts[i].dy;
        for (var j = 1; j < sampled.length; j++) {
          if (ascending) {
            expect(sampled[j].dy, greaterThanOrEqualTo(sampled[j - 1].dy - 1e-5));
          } else {
            expect(sampled[j].dy, lessThanOrEqualTo(sampled[j - 1].dy + 1e-5));
          }
        }
      }
    });
  });

  group('splitChartRuns', () {
    test('bridges null and non-finite values to match HistorySeries.spotsAgainst', () {
      const values = <double?>[
        10,
        20,
        null,
        30,
        double.nan,
        40,
        double.infinity,
        50,
        null,
      ];
      const times = [100, 200, 300, 400, 500, 600, 700, 800, 900];
      final runs = splitChartRuns(values, times);
      expect(runs, const [
        [
          Offset(100, 10),
          Offset(200, 20),
          Offset(400, 30),
          Offset(600, 40),
          Offset(800, 50),
        ],
      ]);

      final spots = const HistorySeries('s', Color(0xFF000000), values)
          .spotsAgainst(times)
          .map((s) => Offset(s.x, s.y))
          .toList();
      expect(runs.single, spots);
    });

    test('splits only on breaks, including break-on-null', () {
      const values = <double?>[10, 20, null, 30, 40, 50];
      const times = [100, 200, 300, 400, 500, 600];
      const breaks = {2, 5};
      final runs = splitChartRuns(values, times, breaks: breaks);
      expect(runs, const [
        [Offset(100, 10), Offset(200, 20)],
        [Offset(400, 30), Offset(500, 40)],
        [Offset(600, 50)],
      ]);

      final spots = const HistorySeries('s', Color(0xFF000000), values)
          .spotsAgainst(times, breaks: breaks);
      final spotRuns = <List<Offset>>[];
      var current = <Offset>[];
      for (final s in spots) {
        if (s.isNull()) {
          if (current.isNotEmpty) {
            spotRuns.add(current);
            current = <Offset>[];
          }
        } else {
          current.add(Offset(s.x, s.y));
        }
      }
      if (current.isNotEmpty) spotRuns.add(current);
      expect(runs, spotRuns);
    });

    test('uses sample index when times is empty and drops trailing overflow', () {
      final runsNoTimes = splitChartRuns(
        const [5, null, 15, 25],
        const [],
        breaks: const {1},
      );
      expect(runsNoTimes, const [
        [Offset(0, 5)],
        [Offset(2, 15), Offset(3, 25)],
      ]);

      final runsShortTimes = splitChartRuns([5, 10, 15], [1000, 2000]);
      expect(runsShortTimes, [
        [const Offset(1000, 5), const Offset(2000, 10)],
      ]);
    });
  });

  group('sliding offset math', () {
    test('progress 0.0 -> +spacing, 1.0 -> 0.0, and clamps bounds', () {
      expect(slidingChartOffsetX(45.0, 0.0), 45.0);
      expect(slidingChartOffsetX(45.0, 0.5), 22.5);
      expect(slidingChartOffsetX(45.0, 1.0), 0.0);
      expect(slidingChartOffsetX(45.0, -0.5), 45.0);
      expect(slidingChartOffsetX(45.0, 1.5), 0.0);
      expect(slidingChartOffsetX(0.0, 0.0), 0.0);
      expect(slidingChartOffsetX(-10.0, 0.0), 0.0);
      expect(slidingChartOffsetX(double.nan, 0.0), 0.0);
    });

    test('slidingTrackSpacing reserves kSlidingMaxSteps bleed slots without left-edge gap', () {
      expect(slidingTrackSpacing(960, slotCount: 100), closeTo(10.0, 1e-6));
      expect(slidingTrackSpacing(300, slotCount: 6), closeTo(150.0, 1e-6));
      expect(slidingTrackSpacing(300, slotCount: 4), closeTo(300.0, 1e-6));
      expect(slidingTrackSpacing(0, slotCount: 100), 0.0);

      // Full StatusHistory.capacity buffer at max accumulated slide (steps = 3.0):
      // oldest sample sits at -(capacity - 1), plotMinX = -(capacity - 1 - 3),
      // so at progress = 0.0 (+3 * spacing), rendered X <= 0.0 (no blank gap).
      const plotWidth = 480.0;
      const cap = StatusHistory.capacity;
      final spacing = slidingTrackSpacing(plotWidth, slotCount: cap);
      final minX = -(cap - 1 - kSlidingMaxSteps).toDouble();
      final oldestTrackX = -(cap - 1).toDouble();
      final basePixelX = ((oldestTrackX - minX) / (0.0 - minX)) * plotWidth;
      final dxAtStart = slidingChartOffsetX(
        spacing,
        0.0,
        steps: kSlidingMaxSteps.toDouble(),
      );
      expect(basePixelX + dxAtStart, lessThanOrEqualTo(1e-6));
    });

    test('splitSlidingTrackRuns right-aligns samples, bridges null, and splits on breaks', () {
      final runs = splitSlidingTrackRuns(
        const [10, 20, null, 40, 50],
        sampleCount: 5,
      );
      expect(runs, const [
        [Offset(-4, 10), Offset(-3, 20), Offset(-1, 40), Offset(0, 50)],
      ]);

      final withBreaks = splitSlidingTrackRuns(
        const [10, 20, 30, 40],
        sampleCount: 4,
        breaks: const {2},
      );
      expect(withBreaks, const [
        [Offset(-3, 10), Offset(-2, 20)],
        [Offset(-1, 30), Offset(0, 40)],
      ]);

      final withBreakOnNull = splitSlidingTrackRuns(
        const [10, 20, null, 40, 50],
        sampleCount: 5,
        breaks: const {2},
      );
      expect(withBreakOnNull, const [
        [Offset(-4, 10), Offset(-3, 20)],
        [Offset(-1, 40), Offset(0, 50)],
      ]);
    });

    test('estimateSlidingIntervalMs follows actual sample cadence and snaps on change', () {
      // Follows 1s agent timestamps even when fallback is 3s.
      expect(
        estimateSlidingIntervalMs(
          times: const [1000, 2000, 3000, 4000],
          fallbackSeconds: 3,
        ),
        closeTo(1000.0, 1e-6),
      );
      // Median resists a single jittery sample.
      expect(
        estimateSlidingIntervalMs(
          times: const [1000, 2000, 3000, 6500, 7500, 8500],
          fallbackSeconds: 3,
        ),
        closeTo(1000.0, 1e-6),
      );
      // Snaps immediately when cadence changes significantly (e.g. 1s -> 5s).
      expect(
        estimateSlidingIntervalMs(
          times: const [1000, 6000, 11000, 16000],
          fallbackSeconds: 3,
          previousEstimateMs: 1000.0,
        ),
        closeTo(5000.0, 1e-6),
      );
      // Falls back to configured interval when no timestamps exist.
      expect(
        estimateSlidingIntervalMs(
          times: const [],
          fallbackSeconds: 5,
        ),
        closeTo(5000.0, 1e-6),
      );
    });
  });

  group('SettingStore smoothChart & slidingChart defaults', () {
    setUp(openTestDb);
    tearDown(closeTestDb);

    test('both default to false and persist updates', () {
      expect(Stores.setting.smoothChart.fetch(), isFalse);
      expect(Stores.setting.slidingChart.fetch(), isFalse);

      Stores.setting.smoothChart.put(true);
      Stores.setting.slidingChart.put(true);

      expect(Stores.setting.smoothChart.fetch(), isTrue);
      expect(Stores.setting.slidingChart.fetch(), isTrue);
    });
  });

  group('MetricChart widget rendering', () {
    testWidgets('renders without GetIt registered (defaults to non-smooth/sliding)', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [10, 40, 25])],
              format: (v) => '${v.toStringAsFixed(0)}%',
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(LineChart), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders smooth=true with CustomPaint, legend, gaps, and bands without GetIt', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [
                HistorySeries('Rx', Color(0xFF2196F3), [10, null, 50, 99, 99, 50]),
                HistorySeries('Tx', Color(0xFFFF9800), [5, 15, 25, null, 45, 30]),
              ],
              times: const [1000, 2000, 3000, 4000, 5000, 6000],
              window: (from: 1000, to: 7000),
              bands: const [(from: 6000, to: 7000, label: 'No data')],
              format: (v) => '${v.toStringAsFixed(0)}%',
              smooth: true,
              sliding: false,
              showEndDot: true,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(LineChart), findsNothing);
      expect(find.byType(CustomPaint), findsWidgets);
      expect(find.text('Rx'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(find.text('Tx'), findsOneWidget);
      expect(find.text('30%'), findsOneWidget);
      expect(find.text('No data'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('renders smooth=false sliding=false via fl_chart LineChart', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [20, 60])],
              format: (v) => '${v.toStringAsFixed(0)}%',
              smooth: false,
              sliding: false,
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(LineChart), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('sliding=true animates Transform.translate when a new sample arrives', (
      tester,
    ) async {
      await getIt.reset();
      MetricChartSpec buildSpec(List<double?> vals, List<int> times) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
            smooth: true,
            sliding: true,
          );

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(buildSpec(const [10, 20, 30], const [1000, 4000, 7000])),
        ),
      );
      await tester.pump();

      double? currentTranslateX() {
        final finder = find.descendant(
          of: find.byType(MetricChart),
          matching: find.byType(Transform),
        );
        if (finder.evaluate().isEmpty) return null;
        return tester.widget<Transform>(finder.first).transform.storage[12];
      }

      // Settled at initial mount -> offset == 0.
      expect(currentTranslateX(), 0.0);

      // Push a new live sample -> should begin translating from +spacing to 0.
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            buildSpec(const [10, 20, 30, 40], const [1000, 4000, 7000, 10000]),
          ),
        ),
      );
      await tester.pump();
      final startX = currentTranslateX()!;
      expect(startX, greaterThan(0.0));

      // Halfway through default 3s interval -> roughly half spacing.
      await tester.pump(const Duration(milliseconds: 1500));
      final midX = currentTranslateX()!;
      expect(midX, greaterThan(0.0));
      expect(midX, lessThan(startX));

      // End of interval -> lands at 0.0.
      await tester.pump(const Duration(milliseconds: 1600));
      expect(currentTranslateX(), closeTo(0.0, 1e-6));
      expect(tester.takeException(), isNull);
    });

    testWidgets('sliding=true syncs duration to 1s sample cadence and preserves phase on early arrival', (
      tester,
    ) async {
      await getIt.reset();
      MetricChartSpec buildSpec(List<double?> vals, List<int> times) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
            smooth: true,
            sliding: true,
          );

      double currentTranslateX() {
        final finder = find.descendant(
          of: find.byType(MetricChart),
          matching: find.byType(Transform),
        );
        return tester.widget<Transform>(finder.first).transform.storage[12];
      }

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(buildSpec(const [10, 20, 30], const [1000, 2000, 3000])),
        ),
      );
      await tester.pump();
      expect(currentTranslateX(), 0.0);

      // Push a 1s sample -> starts at +1*spacing (fixed slot width).
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            buildSpec(const [10, 20, 30, 40], const [1000, 2000, 3000, 4000]),
          ),
        ),
      );
      await tester.pump();
      final oneStepDx = currentTranslateX();
      expect(oneStepDx, greaterThan(0.0));

      // After 500ms (half of 1s cadence, NOT 3s fallback) -> halfway through.
      await tester.pump(const Duration(milliseconds: 500));
      final halfDx = currentTranslateX();
      expect(halfDx, closeTo(oneStepDx * 0.5, 0.25));

      // Early arrival at 500ms -> continues from 1*spacing + remaining (1.5*spacing)
      // instead of snapping back to 1*spacing.
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            buildSpec(
              const [10, 20, 30, 40, 50],
              const [1000, 2000, 3000, 4000, 5000],
            ),
          ),
        ),
      );
      await tester.pump();
      expect(currentTranslateX(), closeTo(oneStepDx + halfDx, 0.25));

      // Finishes cleanly within ~1s.
      await tester.pump(const Duration(milliseconds: 1100));
      expect(currentTranslateX(), closeTo(0.0, 1e-6));
      expect(tester.takeException(), isNull);
    });

    testWidgets('sliding animation is disabled for axis < 1, animate=false, and reduced motion', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);

      Finder transformFinder() => find.descendant(
        of: find.byType(MetricChart),
        matching: find.byType(Transform),
      );

      MetricChartSpec spec(
        List<double?> vals,
        List<int> times, {
        double axis = 1,
        bool animate = true,
      }) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
            smooth: false,
            sliding: true,
            axis: axis,
            animate: animate,
          );

      // 1) axis < 1 (list card): no slide animation or Transform
      await tester.pumpWidget(
        _wrapChart(MetricChart(spec(const [10, 20], const [1000, 4000], axis: 0))),
      );
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20, 30], const [1000, 4000, 7000], axis: 0)),
        ),
      );
      await tester.pump();
      expect(transformFinder(), findsNothing);

      // 2) animate: false: no slide animation or Transform
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20], const [1000, 4000], animate: false)),
        ),
      );
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            spec(const [10, 20, 30], const [1000, 4000, 7000], animate: false),
          ),
        ),
      );
      await tester.pump();
      expect(transformFinder(), findsNothing);

      // 3) disableAnimations / MotionPref.reduce: no slide animation or Transform
      Stores.setting.motionPref.put(MotionPref.reduce);
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20], const [1000, 4000])),
          disableAnimations: true,
        ),
      );
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(spec(const [10, 20, 30], const [1000, 4000, 7000])),
          disableAnimations: true,
        ),
      );
      await tester.pump();
      expect(transformFinder(), findsNothing);
    });

    testWidgets('tooltip skips clipped off-screen incoming sample during slide', (
      tester,
    ) async {
      await getIt.reset();
      MetricChartSpec buildSpec(List<double?> vals, List<int> times) =>
          MetricChartSpec(
            series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
            times: times,
            window: (from: times.first, to: times.last),
            format: (v) => '${v.toStringAsFixed(0)}%',
            smooth: true,
            sliding: true,
          );

      await tester.pumpWidget(
        _wrapChart(
          MetricChart(buildSpec(const [10, 42], const [1000, 4000])),
        ),
      );
      await tester.pump();

      // Push a new sample (99%) — at t=0 of slide, 99% is at plotWidth + spacing
      // (clipped off-screen on the right) while 42% is at plotWidth.
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(buildSpec(const [10, 42, 99], const [1000, 4000, 7000])),
        ),
      );
      await tester.pump();

      final chartBox = tester.getRect(find.byType(MetricChart));
      final rightEdge = Offset(chartBox.right - 1, chartBox.center.dy);
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.addPointer());
      await tester.pump();
      await tester.sendEventToBinding(pointer.hover(rightEdge));
      await tester.pump();

      expect(find.text('CPU 42%'), findsOneWidget);
      expect(find.text('CPU 99%'), findsNothing);
    });

    testWidgets('flat constant times.isEmpty rebuild does not slide; live motionPref change updates immediately', (
      tester,
    ) async {
      await openTestDb();
      addTearDown(closeTestDb);
      Stores.setting.motionPref.put(MotionPref.full);

      Finder transformFinder() => find.descendant(
        of: find.byType(MetricChart),
        matching: find.byType(Transform),
      );
      double translateX() =>
          tester.widget<Transform>(transformFinder().first).transform.storage[12];

      MetricChartSpec noTimesSpec(List<double?> vals) => MetricChartSpec(
        series: [HistorySeries('CPU', const Color(0xFF2196F3), vals)],
        format: (v) => '${v.toStringAsFixed(0)}%',
        smooth: true,
        sliding: true,
      );

      await tester.pumpWidget(
        _wrapChart(MetricChart(noTimesSpec(const [50, 50, 50, 50]))),
      );
      await tester.pump();
      expect(translateX(), 0.0);

      // Rebuilding with a new list holding the exact same constant values must not slide.
      await tester.pumpWidget(
        _wrapChart(MetricChart(noTimesSpec([50, 50, 50, 50]))),
      );
      await tester.pump();
      expect(translateX(), 0.0);

      // Switching motionPref to reduce while mounted immediately drops Transform.
      Stores.setting.motionPref.put(MotionPref.reduce);
      await tester.pump();
      expect(transformFinder(), findsNothing);
    });

    testWidgets('interactive tooltip shows on hover/press when axis >= 1', (
      tester,
    ) async {
      await getIt.reset();
      await tester.pumpWidget(
        _wrapChart(
          MetricChart(
            MetricChartSpec(
              series: const [HistorySeries('CPU', Color(0xFF2196F3), [25, 75])],
              times: const [1000, 2000],
              format: (v) => '${v.toStringAsFixed(0)}%',
              smooth: true,
              axis: 1,
            ),
          ),
        ),
      );
      await tester.pump();

      final chartBox = tester.getRect(find.byType(MetricChart));
      final target = Offset(chartBox.right - 12, chartBox.center.dy);

      // Touch press/drag
      final touch = await tester.startGesture(target);
      await tester.pump(const Duration(milliseconds: 150));
      expect(find.text('CPU 75%'), findsOneWidget);
      await touch.up();
      await tester.pump();
      expect(find.text('CPU 75%'), findsNothing);

      // Mouse hover
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.addPointer());
      await tester.pump();
      await tester.sendEventToBinding(pointer.hover(target));
      await tester.pump();
      expect(find.text('CPU 75%'), findsOneWidget);

      await tester.sendEventToBinding(pointer.hover(Offset.zero));
      await tester.pump();
      expect(find.text('CPU 75%'), findsNothing);
    });
  });
}
