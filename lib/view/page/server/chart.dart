import 'dart:math' as math;

import 'package:fl_chart/fl_chart.dart';
import 'package:fl_lib/fl_lib.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
import 'package:server_box/data/model/app/motion.dart';
import 'package:server_box/data/model/server/status/status_history.dart';
import 'package:server_box/data/provider/server/reading_fmt.dart';
import 'package:server_box/data/res/default.dart';
import 'package:server_box/data/store/setting.dart';
import 'package:server_box/data/store/stores.dart';
import 'package:server_box/view/page/server/detail/window_gaps.dart';

/// What a reading's history is drawn as, wherever it is drawn.
///
/// Pulled out of the detail page so that the card in the list can draw the
/// same chart: the card grows into that page, and a bar sparkline cannot
/// become a line chart without the change being the thing you notice. One
/// widget, one axis, one set of lines — what differs between the two is how
/// much of it is faded in.
/// A stretch of the window with nothing in it, and why.
///
/// The axis is the window that was asked for, so a window the samples do not
/// fill has to say so rather than let the line span it: a chart that joins
/// 09:37 to now through a four-minute hole draws a machine that was idle, and
/// one that compresses three stored hours into a 24-hour axis lies about what
/// it is showing.
typedef ChartBand = ({int from, int to, String label});

/// Keeps [child] as it was for as long as [hold].
///
/// For a subtree that is expensive to build and has nothing to say while
/// something else is moving. A chart is the case this exists for: while the
/// card in the list grows into the page, what is around the chart changes on
/// every frame, and the chart is handed a new window each time because its
/// axis runs to *now*. Rebuilding it for that means walking every sample, and
/// then handing fl_chart a new `LineChartData` to diff, sixty times a second —
/// for a line that has not changed and a window that has moved by a third of a
/// second.
///
/// Keeps the last stable child while the parent transition is in progress.
///
/// The child must be captured at the transition boundary. Capturing one build
/// early leaves stale chart content visible during the reverse animation.
class Held extends StatefulWidget {
  const Held({super.key, required this.hold, required this.child});

  final bool hold;
  final Widget child;

  @override
  State<Held> createState() => _HeldState();
}

class _HeldState extends State<Held> {
  late Widget _held = widget.child;

  @override
  void didUpdateWidget(Held old) {
    super.didUpdateWidget(old);
    if (!widget.hold || !old.hold) _held = widget.child;
  }

  @override
  Widget build(BuildContext context) => _held;
}

/// One chart: the series drawn on its shared axis, and how to label that axis.
class MetricChartSpec {
  final List<HistorySeries> series;
  final String Function(double) format;

  /// The instant of each sample, shared by every series because they are
  /// index-aligned by construction. Empty plots against the sample index,
  /// which is what a chart with no window to honour wants.
  final List<int> times;

  /// The window the axis covers, whether or not the samples reach its edges.
  /// Null takes the extent of the data, as a chart with no [times] must.
  final ({int from, int to})? window;

  /// The stretches of [window] no sample falls in.
  final List<ChartBand> bands;

  /// How tall the plot is, which the focus card decides by how much room the
  /// window has: a shape is only readable in so little height.
  final double height;

  /// Whether [height] is the whole block rather than the plot.
  ///
  /// The focus card draws one metric at a time and the metrics do not agree on
  /// how many lines they have — a legend under two series, none under one — so
  /// without this the card changed height as the reader moved between them.
  /// Filling takes the difference out of the plot instead.
  final bool fill;

  /// Whether the values are byte-based, so the axis should step in multiples
  /// of 1024 rather than of 10 — see [niceAxis]
  final bool binaryScale;

  /// How much of the chart's own chrome is drawn: the scale down the left,
  /// the lines across, the room above and below that its outermost labels
  /// hang into, and the touch that puts a value under the pointer.
  ///
  /// 0 is the same line with none of it, which is what a chart the height of
  /// two lines of text can show — five tick labels in 44 points is a smear.
  /// Anything between is the one growing into the other: the gutter is a
  /// width, so the plot narrows into it rather than jumping when it appears.
  ///
  /// The scale itself does not change with this. What the line is drawn
  /// against is the same at both ends, or the card and the page would be two
  /// different readings of the same numbers.
  final double axis;

  /// Whether a single-series chart draws a vertical gradient wash under its
  /// line.
  final bool areaFill;

  /// Whether the newest sample point draws a terminal dot.
  final bool showEndDot;

  /// Optional explicit upper bound for the Y axis; falls back to `100` for
  /// percentage charts and auto-scales otherwise.
  final double? yMax;

  /// Whether live data updates interpolate over 150ms in `fl_chart`.
  /// Disabled for multi-chart matrix grids and polling plugin charts so
  /// updates do not spin concurrent 120fps lerp tickers during scroll.
  final bool animate;

  /// When non-null, draws the legend even for a single rendered series unless
  /// that series' label is in this set (e.g. the card's own label or `Total`).
  /// Evaluated against the post-filtered `activeSeries` so a multi-selection
  /// with empty series still labels the lone drawn device line.
  final Set<String>? singleLegendExcept;

  /// Whether lines render with horizontal-tangent cubic Bézier curves instead
  /// of straight segments. When null, reads [SettingStore.smoothChart].
  final bool? smooth;

  /// Whether live detail charts slide smoothly leftwards as new samples
  /// arrive. When null, reads [SettingStore.slidingChart].
  final bool? sliding;

  const MetricChartSpec({
    required this.series,
    required this.format,
    this.times = const [],
    this.window,
    this.bands = const [],
    this.binaryScale = false,
    this.height = 110,
    this.fill = false,
    this.axis = 1,
    this.areaFill = true,
    this.showEndDot = false,
    this.yMax,
    this.animate = true,
    this.singleLegendExcept,
    this.smooth,
    this.sliding,
  });

  bool get hasData => series.any((s) => s.hasSpots);

  double? get ceiling => yMax ?? (format == ReadingFmt.pct ? 100 : null);
}

/// One chart plus the legend line carrying each series' latest value —
/// mirrors `monitor/frontend/src/components/LineChart.svelte`.
///
/// The same widget on a card in the list and on the page that card grows into:
/// what changes between them is the height and how much of the chrome is
/// faded in, not what is drawing the line.
class MetricChart extends StatelessWidget {
  const MetricChart(this.spec, {super.key});

  final MetricChartSpec spec;

  @override
  Widget build(BuildContext context) {
    final activeSeries = <HistorySeries>[];
    final activeSpots = <List<FlSpot>>[];
    final breaks = sampleBreaks(spec.times);
    for (final s in spec.series) {
      final spots = s.spotsAgainst(spec.times, breaks: breaks);
      if (spots.isEmpty) continue;
      activeSeries.add(s);
      activeSpots.add(spots);
    }
    if (activeSeries.isEmpty) return UIs.placeholder;

    final hasStore = getIt.isRegistered<SettingStore>();
    final listenSmooth = spec.smooth == null && hasStore;
    final listenSliding = spec.sliding == null && hasStore;

    Widget wrapSmooth(bool sliding) {
      if (!listenSmooth) {
        return _buildChart(
          context,
          activeSeries: activeSeries,
          activeSpots: activeSpots,
          breaks: breaks,
          smooth: spec.smooth ?? false,
          sliding: sliding,
        );
      }
      return ValueListenableBuilder<bool>(
        valueListenable: Stores.setting.smoothChart.listenable(),
        builder: (context, smooth, _) => _buildChart(
          context,
          activeSeries: activeSeries,
          activeSpots: activeSpots,
          breaks: breaks,
          smooth: smooth,
          sliding: sliding,
        ),
      );
    }

    if (!listenSliding) {
      return wrapSmooth(spec.sliding ?? false);
    }
    return ValueListenableBuilder<bool>(
      valueListenable: Stores.setting.slidingChart.listenable(),
      builder: (context, sliding, _) => wrapSmooth(sliding),
    );
  }

  Widget _buildChart(
    BuildContext context, {
    required List<HistorySeries> activeSeries,
    required List<List<FlSpot>> activeSpots,
    required Set<int> breaks,
    required bool smooth,
    required bool sliding,
  }) {
    final singleSeries = activeSeries.length == 1;
    final clampedAxis = spec.axis.clamp(0.0, 1.0);
    final hasLegend =
        spec.axis >= 1 &&
        (activeSeries.length > 1 ||
            (activeSeries.length == 1 &&
                spec.singleLegendExcept != null &&
                !spec.singleLegendExcept!.contains(activeSeries.single.label)));
    final body = Padding(
      // The extra bottom allowance is only for the axis' own overflow: fl_chart
      // centres the lowest label on the bottom gridline, so roughly half of it
      // hangs outside the plot box. A legend below already absorbs that, and
      // adding the allowance there too left a visible gap under the card.
      //
      // The top keeps the topmost axis label off whatever heading is above it;
      // at 7 the two touched.
      //
      // Nothing at the sides. What this is drawn in has an inset of its own,
      // and 17 more on each was a chart 34 in from the edge of its card with
      // a gutter on top of that — a fifth of a phone's width spent on holding
      // the line away from a heading it lines up with better.
      padding: EdgeInsets.lerp(
        EdgeInsets.zero,
        EdgeInsets.fromLTRB(0, 15, 0, hasLegend ? 0 : 15),
        clampedAxis,
      )!,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          () {
            final deferAnim =
                spec.animate &&
                spec.axis >= 1 &&
                Scrollable.recommendDeferredLoadingForContext(context);
            final tooltipFont = Theme.of(context).textTheme.bodyMedium!;
            final Widget plotWidget;
            if (smooth || sliding) {
              plotWidget = _SmoothSlidingChart(
                series: activeSeries,
                times: spec.times,
                format: spec.format,
                tooltipFont: tooltipFont,
                binaryScale: spec.binaryScale,
                ceiling: spec.ceiling,
                window: spec.window,
                bands: spec.bands,
                breaks: breaks,
                axis: clampedAxis,
                areaFill: spec.areaFill,
                showEndDot: spec.showEndDot,
                animate: spec.animate && !deferAnim && breaks.isEmpty,
                smooth: smooth,
                sliding: sliding,
              );
            } else {
              final alone = [for (final spots in activeSpots) _aloneIn(spots)];
              final bars = <LineChartBarData>[
                for (var i = 0; i < activeSeries.length; i++)
                  LineChartBarData(
                    spots: activeSpots[i],
                    // Straight: fl_chart's curve passes above and below the
                    // samples (`[50, 99, 99, 50]` peaks near 103), and its
                    // overshoot guard flattens every curve back to straight
                    // anyway.
                    isCurved: false,
                    barWidth: 1.8,
                    isStrokeCapRound: true,
                    isStrokeJoinRound: true,
                    color: activeSeries[i].color,
                    // A lone sample is a point, and there is nothing to draw a
                    // line between: with the dots off, the first poll's worth
                    // of a machine was a plot with nothing in it, for as long
                    // as the second took to arrive. From two on it is the
                    // line, and a dot per sample on it would be what is read
                    // instead. The same between two breaks.
                    dotData: FlDotData(
                      show: alone[i].isNotEmpty || spec.showEndDot,
                      checkToShowDot: (spot, barData) =>
                          alone[i].contains(spot) ||
                          (spec.showEndDot &&
                              identical(spot, barData.spots.last)),
                      getDotPainter: (_, _, _, _) => FlDotCirclePainter(
                        radius: spec.showEndDot ? 2.6 : 2,
                        color: activeSeries[i].color,
                        strokeWidth: 0,
                      ),
                    ),
                    belowBarData: BarAreaData(
                      show: singleSeries && spec.areaFill,
                      gradient: singleSeries && spec.areaFill
                          ? LinearGradient(
                              begin: Alignment.topCenter,
                              end: Alignment.bottomCenter,
                              colors: [
                                activeSeries[i].color.withValues(alpha: 0.20),
                                activeSeries[i].color.withValues(alpha: 0.0),
                              ],
                            )
                          : null,
                    ),
                  ),
              ];
              plotWidget = buildHistoryLineChart(
                bars,
                series: activeSeries,
                format: spec.format,
                tooltipFont: tooltipFont,
                binaryScale: spec.binaryScale,
                ceiling: spec.ceiling,
                window: spec.window,
                bands: spec.bands,
                axis: clampedAxis,
                // Between two lists of points fl_chart moves each to the one
                // at its index, and a break to where a point was: the line
                // would close over it for as long as that takes.
                animate: spec.animate && !deferAnim && breaks.isEmpty,
              );
            }
            final plot = RepaintBoundary(child: plotWidget);
            return spec.fill
                ? Expanded(child: plot)
                : SizedBox(height: spec.height, child: plot);
          }(),
          // Only worth drawing when there is something to tell apart. A lone
          // line needs no key: the card already names its subject, and the
          // value is a touch away in the tooltip.
          if (hasLegend) ...[
            UIs.height13,
            Wrap(
              spacing: 13,
              runSpacing: 3,
              children: [
                for (final s in activeSeries)
                  if (s.latest != null)
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 7,
                          height: 7,
                          decoration: BoxDecoration(
                            color: s.color,
                            shape: BoxShape.circle,
                          ),
                        ),
                        UIs.width7,
                        Flexible(
                          child: Text(
                            s.label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: UIs.text12Grey,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          spec.format(s.latest!),
                          style: UIs.text12Grey,
                        ),
                      ],
                    ),
              ],
            ),
          ],
        ],
      ),
    );
    return spec.fill ? SizedBox(height: spec.height, child: body) : body;
  }
}


/// The points of [spots] with a break, or an end, on both sides.
Set<FlSpot> _aloneIn(List<FlSpot> spots) => {
  for (var i = 0; i < spots.length; i++)
    if (spots[i].isNotNull() &&
        (i == 0 || spots[i - 1].isNull()) &&
        (i == spots.length - 1 || spots[i + 1].isNull()))
      spots[i],
};

/// One line. Reads straight off a [StatusHistory] ring buffer, whose gaps are
/// `null` for "not measured at that sample" — those points are skipped rather
/// than plotted as 0, so an interface that only just appeared doesn't drag the
/// line down to the axis.
class HistorySeries {
  final String label;
  final Color color;
  final List<double?> values;

  const HistorySeries(this.label, this.color, this.values);

  /// Whether there is anything to draw, which is what every caller asking for
  /// [spots] was really asking.
  bool get hasSpots => values.any((e) => e != null && e.isFinite);

  /// The points, against [times] where the chart has a window to honour and
  /// against the sample index where it does not.
  ///
  /// A sample with no instant is dropped rather than placed at 0: the two
  /// lists are built together and a mismatch means the buffer moved under the
  /// build, not that the reading happened at the epoch.
  ///
  /// The line stops before each of [breaks] ([sampleBreaks]) and starts again
  /// there. It goes on over a sample without this reading: an agent leaves an
  /// idle interface out of the samples between two zeros.
  List<FlSpot> spotsAgainst(
    List<int> times, {
    Set<int> breaks = const {},
  }) {
    final spots = <FlSpot>[];
    var broken = false;
    final length = times.isEmpty
        ? values.length
        : math.min(values.length, times.length);
    for (var i = 0; i < length; i++) {
      broken = broken || breaks.contains(i);
      final v = values[i];
      if (v == null || !v.isFinite) continue;
      if (broken && spots.isNotEmpty) spots.add(FlSpot.nullSpot);
      broken = false;
      spots.add(FlSpot(times.isEmpty ? i.toDouble() : times[i].toDouble(), v));
    }
    return spots;
  }

  double? get latest {
    for (var i = values.length - 1; i >= 0; i--) {
      final v = values[i];
      if (v != null && v.isFinite) return v;
    }
    return null;
  }
}

/// The axis of a chart of what this app watched itself: from the first reading
/// it draws to the last sample taken.
///
/// It ran from the first *sample* to the clock, and a line reached neither
/// end. The left was a poll short because a reading that is a difference has
/// none at the first sample — CPU is the share of the counters between two
/// reads — and the right was short by however long ago the last sample was
/// taken: up to a poll, and for an agent its collection cycle plus whatever
/// the two clocks disagree by. Neither says anything about the machine, and
/// both are a share of the window that is largest exactly when the window is
/// shortest: a fifth of the chart for a machine connected ten seconds ago.
///
/// [until] is the clock, given once the readings have stopped. That distance
/// is the one worth seeing, and it is the only time the axis runs past the
/// last sample.
///
/// To the last *sample* rather than the last reading drawn, so a reading that
/// is no longer being taken ends where it ended instead of being stretched up
/// to the present.
({int from, int to})? watchedWindow(
  List<int> times,
  List<HistorySeries> series, {
  int? until,
}) {
  if (times.isEmpty) return null;
  int? from;
  for (final s in series) {
    final length = math.min(s.values.length, times.length);
    for (var i = 0; i < length; i++) {
      final v = s.values[i];
      if (v == null || !v.isFinite) continue;
      if (from == null || times[i] < from) from = times[i];
      break;
    }
  }
  if (from == null) return null;
  final last = times.last;
  return (from: from, to: until != null && until > last ? until : last);
}

/// Picks an axis whose ticks land on round numbers.
///
/// Deriving the interval from the data instead (`peak * 1.1 / 4`) produced
/// ticks like 48.4°C and 514.5 KB/s: hard to read, and wide enough that every
/// chart had to reserve a gutter for them.
///
/// [binary] selects the progression. Byte rates are formatted in powers of
/// 1024, so a decimal-round step of 500 000 renders as "488.3 KB/s"; stepping
/// in multiples of 1024 gives "512 KB/s".
({double bottom, double top, double interval}) niceAxis({
  required double trough,
  required double peak,
  required bool binary,
  double? ceiling,
}) {
  // Below this the labels repeat: the formatters carry one decimal for
  // percentages and °C, and whole bytes for rates
  final minInterval = binary ? 1.0 : 0.1;

  if (!peak.isFinite || !trough.isFinite) {
    return binary
        ? (bottom: 0.0, top: 1024.0, interval: 256.0)
        : (bottom: 0.0, top: 1.0, interval: 0.25);
  }

  final minData = math.min(trough, peak);
  final maxData = math.max(trough, peak);
  final rawSpan = maxData - minData;
  if (!rawSpan.isFinite) {
    return binary
        ? (bottom: 0.0, top: 1024.0, interval: 256.0)
        : (bottom: 0.0, top: 1.0, interval: 0.25);
  }

  const targetTicks = 4;
  var lo = minData;
  var hi = maxData;

  // A flat or nearly-flat line (e.g. 9.14%..9.19%) has too little span to form
  // readable ticks and magnifies tiny noise into full-height spikes while
  // leaving zero interior grid lines. Give it a proportional minimum span and
  // centre it instead.
  final minSpan = math.max(
    math.max(minData.abs(), maxData.abs()) * 0.1,
    minInterval * targetTicks,
  );
  if (rawSpan < minSpan) {
    final pad = (minSpan - rawSpan) / 2;
    lo -= pad;
    hi += pad;
    if (minData >= 0 && lo < 0) {
      hi -= lo;
      lo = 0;
    }
    // A line flat at or near the top has all of its room below it.
    if (ceiling != null && maxData <= ceiling && hi > ceiling) {
      lo -= hi - ceiling;
      hi = ceiling;
    }
  }

  final raw = (hi - lo) / targetTicks;
  final fallbackTop = ceiling ?? 100.0;
  if (!lo.isFinite || !hi.isFinite || !raw.isFinite || raw <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }

  double interval;
  if (binary) {
    var unit = 1.0;
    while ((unit * 1024).isFinite && unit * 1024 <= raw) {
      unit *= 1024;
    }
    const steps = [1, 2, 4, 8, 16, 32, 64, 128, 256, 512, 1024];
    final norm = raw / unit;
    interval = steps.firstWhere((s) => s >= norm, orElse: () => 1024) * unit;
  } else {
    final exp = (math.log(raw) / math.ln10).floorToDouble();
    final mag = math.pow(10, exp).toDouble();
    if (!mag.isFinite || mag <= 0) {
      return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
    }
    const steps = [1.0, 2.0, 2.5, 5.0, 10.0];
    final norm = raw / mag;
    interval = steps.firstWhere((s) => s >= norm, orElse: () => 10.0) * mag;
  }
  if (interval < minInterval) interval = minInterval;
  if (!interval.isFinite || interval <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }

  // Snap outwards to whole intervals, which is also where the margin around
  // the data comes from. Data that never went negative doesn't get a negative
  // axis: an idle interface reading "-2 B/s" is not a smaller number, it's an
  // impossible one.
  var bottom = (lo / interval).floorToDouble() * interval;
  if (minData >= 0 && bottom < 0) bottom = 0;
  var top = (hi / interval).ceilToDouble() * interval;
  // The same for the top, when the readings have one: a share held at 100%
  // is drawn against an axis ending there, not at 105%.
  if (ceiling != null && maxData <= ceiling && top > ceiling) top = ceiling;
  if (top <= bottom) top = bottom + interval;
  if (!bottom.isFinite || !top.isFinite || !interval.isFinite || interval <= 0) {
    return (bottom: 0, top: fallbackTop, interval: fallbackTop / 4);
  }
  return (bottom: bottom, top: top, interval: interval);
}

/// Width to reserve for the left axis, from the labels it will actually draw.
double axisWidth(
  double bottom,
  double top,
  double interval,
  String Function(double) format,
) {
  if (!bottom.isFinite || !top.isFinite || !interval.isFinite || interval <= 0) {
    return 44.0;
  }
  var longest = 0;
  var ticks = 0;
  for (
    var v = bottom;
    v <= top + interval / 2 && ticks < 32;
    v += interval, ticks++
  ) {
    if (!v.isFinite) break;
    final len = format(v).length;
    if (len > longest) longest = len;
  }
  // ~7px per glyph at UIs.text12Grey, plus fl_chart's own 8px label gap
  return (longest * 7.0 + 10).clamp(32.0, 72.0);
}

/// Multi-series chart. Every series shares one axis, whose bounds come from
/// the data rather than from a fixed range.
///
/// Anchoring at 0 was tried first and spent most of the plot on empty axis:
/// a CPU idling at 8% and a machine sitting at 40 °C both drew a flat line
/// hugging the bottom edge. Both bounds now snap outwards to whole intervals,
/// which is also where the margin around the data comes from.
Widget buildHistoryLineChart(
  List<LineChartBarData> bars, {
  required List<HistorySeries> series,
  required String Function(double) format,
  /// The theme's body text, whose families the tooltip takes. Only the
  /// families: a tooltip has no body's metrics to inherit.
  required TextStyle tooltipFont,
  bool binaryScale = false,
  double? ceiling,
  ({int from, int to})? window,
  List<ChartBand> bands = const [],
  double axis = 1,
  bool animate = true,
}) {
  // fl_chart throws a LateInitializationError on `mostLeftSpot` when handed a
  // bar with no spots at all
  if (bars.isEmpty || bars.every((b) => b.spots.isEmpty)) {
    return UIs.placeholder;
  }

  var peak = double.negativeInfinity;
  var trough = double.infinity;
  double? firstX;
  var allSameX = true;
  for (final bar in bars) {
    for (final spot in bar.spots) {
      if (spot.isNull()) continue;
      if (spot.y > peak) peak = spot.y;
      if (spot.y < trough) trough = spot.y;
      if (firstX == null) {
        firstX = spot.x;
      } else if (spot.x != firstX) {
        allSameX = false;
      }
    }
  }
  final scale = niceAxis(
    trough: trough,
    peak: peak,
    binary: binaryScale,
    ceiling: ceiling,
  );
  final bottom = scale.bottom;
  final top = scale.top;
  final interval = scale.interval;
  // Scaled rather than switched: the gutter is what the plot is inset by, so
  // a chart that gained one between two frames would shift its whole line.
  final gutter = axisWidth(bottom, top, interval, format) * axis;

  // The window that was asked for, not the extent of what came back. Equal
  // bounds would give fl_chart a zero-width axis, so a window that has
  // collapsed to an instant falls back to the data.
  var minX = window != null && window.to > window.from
      ? window.from.toDouble()
      : null;
  var maxX = window != null && window.to > window.from
      ? window.to.toDouble()
      : null;
  // And the data can be an instant as well: the first reading of a machine,
  // which is drawn as a point. fl_chart puts everything on a zero-width axis
  // at its left edge, half outside the plot; the middle is where one point
  // with nothing on either side of it belongs.
  if ((minX == null || maxX == null) && allSameX && firstX != null) {
    minX = firstX - 1;
    maxX = firstX + 1;
  }

  final chart = LineChart(
      // Off on list cards (`axis == 0`) and while morphing (`0 < axis < 1`).
      //
      // fl_chart answers new data by lerping from the old to it over 150ms —
      // every bar, and every spot of every bar. Running that lerp on every
      // list card on every poll tick spins dozens of concurrent 120fps tickers
      // and saturates the raster thread. Keep smooth interpolation only for the
      // open detail chart (`axis >= 1`).
      duration: (!animate || axis < 1)
          ? Duration.zero
          : const Duration(milliseconds: 150),
      LineChartData(
      // A card is read at a glance and has nothing to hold a tooltip; the
      // page it becomes is where a value under the pointer belongs.
      lineTouchData: LineTouchData(
        enabled: axis >= 1,
        touchTooltipData: LineTouchTooltipData(
          tooltipPadding: const EdgeInsets.all(5),
          tooltipBorderRadius: BorderRadius.circular(8),
          // fl_chart wraps at 120 by default, which folded rows like
          // "gas gauge battery 33°C" onto three lines
          maxContentWidth: 220,
          // A spot near the top of the plot puts the tooltip outside the box,
          // where the card clips it. Reflowing it back inside keeps the axis
          // honest — the alternative, reserving headroom by inflating maxY,
          // would permanently shrink the plot for a transient overlay and
          // cannot work at all on the fixed 0-100% charts.
          fitInsideVertically: true,
          fitInsideHorizontally: true,
          getTooltipItems: (touchedSpots) => touchedSpots.map((e) {
            final label = e.barIndex < series.length
                ? series[e.barIndex].label
                : '';
            return LineTooltipItem(
              '$label ${format(e.y)}',
              // One colour for every line. Tinting each row to match its
              // series repeated what the legend already encodes, and on the
              // tooltip's own background the lighter series read as washed
              // out next to the darker ones.
              //
              // A fresh style rather than `copyWith` on the theme's: what is
              // wanted from it is the family, and the rest of `bodyMedium` —
              // its line height (1.43) and tracking (0.25) — is a 14pt body's.
              TextStyle(
                fontFamily: tooltipFont.fontFamily,
                fontFamilyFallback: tooltipFont.fontFamilyFallback,
                fontSize: 11,
                fontWeight: FontWeight.w600,
                color: Colors.white,
              ),
            );
          }).toList(),
        ),
        handleBuiltInTouches: true,
      ),
      gridData: FlGridData(
        show: axis > 0,
        drawVerticalLine: false,
        horizontalInterval: interval,
        getDrawingHorizontalLine: (value) => FlLine(
          color: const Color(
            0xFF585B5E,
          ).withValues(alpha: 0.12 * axis.clamp(0.0, 1.0)),
          strokeWidth: 1,
        ),
      ),
      titlesData: FlTitlesData(
        show: true,
        rightTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
        topTitles: const AxisTitles(sideTitles: SideTitles(showTitles: false)),
        bottomTitles: const AxisTitles(
          sideTitles: SideTitles(showTitles: false),
        ),
        leftTitles: AxisTitles(
          sideTitles: SideTitles(
            showTitles: axis > 0,
            // Without an explicit interval fl_chart emits a label per pixel
            // step, which stacked them into an unreadable smear
            interval: interval,
            // Sized to the labels this axis will actually draw. A fixed
            // reserve had to assume the worst case, which left a wide empty
            // gutter on every chart whose ticks happened to be short.
            reservedSize: gutter,
            getTitlesWidget: (val, meta) => SideTitleWidget(
              meta: meta,
              child: Text(
                format(val),
                style: UIs.text12Grey.copyWith(
                  color: UIs.text12Grey.color?.withValues(alpha: axis),
                ),
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.visible,
              ),
            ),
          ),
        ),
      ),
      borderData: FlBorderData(show: false),
      clipData: const FlClipData(
        top: true,
        bottom: true,
        left: false,
        right: false,
      ),
      minX: minX,
      maxX: maxX,
      minY: bottom,
      maxY: top,
      lineBarsData: bars,
    ),
  );

  if (bands.isEmpty || minX == null || maxX == null) return chart;
  return buildBandedChart(
    chart,
    bands: bands,
    minX: minX,
    maxX: maxX,
    axisWidth: gutter,
  );
}

/// The chart with the empty stretches of its window marked on it.
///
/// Drawn over the plot rather than as fl_chart range annotations so the label
/// can sit in the band: what makes a gap readable is the sentence in it, and
/// an unlabelled grey rectangle is just a second background.
Widget buildBandedChart(
  Widget chart, {
  required List<ChartBand> bands,
  required double minX,
  required double maxX,
  required double axisWidth,
}) {
  return LayoutBuilder(
    builder: (context, cons) {
      final plotWidth = cons.maxWidth - axisWidth;
      if (plotWidth <= 0) return chart;
      double atX(int x) =>
          axisWidth + plotWidth * ((x - minX) / (maxX - minX)).clamp(0.0, 1.0);

      final scheme = Theme.of(context).colorScheme;
      return Stack(
        children: [
          Positioned.fill(child: chart),
          for (final band in bands)
            () {
              final left = atX(band.from);
              final right = atX(band.to);
              // The edge against the data, which is where the reading stops.
              // The other edge is the end of the axis and needs no line.
              final againstDataOnLeft = band.from > minX;
              return Positioned(
                left: left,
                width: (right - left).clamp(0.0, plotWidth),
                top: 0,
                bottom: 0,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: scheme.onSurface.withValues(alpha: 0.04),
                    border: Border(
                      left: againstDataOnLeft
                          ? BorderSide(color: scheme.outlineVariant)
                          : BorderSide.none,
                      right: againstDataOnLeft
                          ? BorderSide.none
                          : BorderSide(color: scheme.outlineVariant),
                    ),
                  ),
                  child: Center(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Text(
                        band.label,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: UIs.text11Grey,
                      ),
                    ),
                  ),
                ),
              );
            }(),
        ],
      );
    },
  );
}

/// Splits [values] into contiguous runs of finite samples, skipping `null` and
/// non-finite entries to match [HistorySeries.spotsAgainst], and breaking only
/// on sample indices in [breaks].
List<List<Offset>> splitChartRuns(
  List<double?> values,
  List<int> times, {
  Set<int> breaks = const {},
}) {
  final runs = <List<Offset>>[];
  var current = <Offset>[];
  var broken = false;
  final length = times.isEmpty
      ? values.length
      : math.min(values.length, times.length);
  for (var i = 0; i < length; i++) {
    broken = broken || breaks.contains(i);
    final v = values[i];
    if (v == null || !v.isFinite) continue;
    if (broken && current.isNotEmpty) {
      runs.add(current);
      current = <Offset>[];
    }
    broken = false;
    final x = times.isEmpty ? i.toDouble() : times[i].toDouble();
    current.add(Offset(x, v));
  }
  if (current.isNotEmpty) runs.add(current);
  return runs;
}

/// Splits [values] into contiguous runs indexed against a Mission Center-style
/// right-aligned fixed-stride sliding track (`x = i - (sampleCount - 1)`),
/// where the newest sample always sits at `0.0` and older samples step left by
/// `-1.0` per slot so existing points never rescale when new samples arrive.
List<List<Offset>> splitSlidingTrackRuns(
  List<double?> values, {
  required int sampleCount,
  Set<int> breaks = const {},
}) {
  final runs = <List<Offset>>[];
  if (sampleCount <= 0) return runs;
  final length = math.min(values.length, sampleCount);
  final lastIndex = sampleCount - 1;
  var current = <Offset>[];
  var broken = false;
  for (var i = 0; i < length; i++) {
    broken = broken || breaks.contains(i);
    final v = values[i];
    if (v == null || !v.isFinite) continue;
    if (broken && current.isNotEmpty) {
      runs.add(current);
      current = <Offset>[];
    }
    broken = false;
    current.add(Offset((i - lastIndex).toDouble(), v));
  }
  if (current.isNotEmpty) runs.add(current);
  return runs;
}

/// Builds a horizontal-tangent cubic Bézier path through [points], strictly
/// bounded within `[min(y0, y1), max(y0, y1)]` on every segment so curves
/// never overshoot local extrema.
Path buildSmoothChartPath(List<Offset> points) {
  final path = Path();
  if (points.isEmpty) return path;
  path.moveTo(points.first.dx, points.first.dy);
  for (var i = 0; i < points.length - 1; i++) {
    final p0 = points[i];
    final p1 = points[i + 1];
    final midX = (p0.dx + p1.dx) / 2;
    path.cubicTo(midX, p0.dy, midX, p1.dy, p1.dx, p1.dy);
  }
  return path;
}

/// Builds a straight-segment polyline path through [points].
Path buildStraightChartPath(List<Offset> points) {
  final path = Path();
  if (points.isEmpty) return path;
  path.moveTo(points.first.dx, points.first.dy);
  for (var i = 1; i < points.length; i++) {
    path.lineTo(points[i].dx, points[i].dy);
  }
  return path;
}

/// Computes horizontal translation for sliding chart frames: `+spacing * steps`
/// at `progress == 0.0` so the incoming segment stays clipped on the right, and
/// `0.0` at `progress == 1.0`.
double slidingChartOffsetX(
  double spacing,
  double progress, {
  double steps = 1.0,
}) {
  if (!spacing.isFinite || spacing <= 0 || !steps.isFinite || steps <= 0) {
    return 0.0;
  }
  return spacing * steps * (1.0 - progress.clamp(0.0, 1.0));
}

/// Maximum accumulated sample steps a sliding chart animation can lag by.
const kSlidingMaxSteps = 3;

int _slidingVisibleIntervals(int slotCount) {
  final bleedSlots = math.min(kSlidingMaxSteps, math.max(1, slotCount - 2));
  return math.max(1, slotCount - 1 - bleedSlots);
}

/// Computes the fixed per-sample pixel spacing for a right-aligned sliding
/// track with [slotCount] total slots, keeping [kSlidingMaxSteps] lead-in
/// bleed samples off the left edge once the buffer is full.
double slidingTrackSpacing(
  double plotWidth, {
  int slotCount = StatusHistory.capacity,
}) {
  if (!plotWidth.isFinite || plotWidth <= 0) return 0.0;
  return plotWidth / _slidingVisibleIntervals(slotCount);
}

/// Estimates the live sample cadence in milliseconds from recent sample
/// timestamps and local arrival timing, falling back to [fallbackSeconds] when
/// no valid intervals are available.
double estimateSlidingIntervalMs({
  required List<int> times,
  required int fallbackSeconds,
  int? measuredArrivalMs,
  double? previousEstimateMs,
}) {
  const minMs = 250.0;
  const maxMs = 60000.0;
  final fallbackMs = ((fallbackSeconds > 0
              ? fallbackSeconds
              : Defaults.updateInterval) *
          1000)
      .toDouble()
      .clamp(minMs, maxMs);

  double? sampleMedianMs;
  if (times.length >= 2) {
    final diffs = <double>[];
    final start = math.max(1, times.length - 5);
    for (var i = start; i < times.length; i++) {
      final dt = (times[i] - times[i - 1]).toDouble();
      if (dt >= minMs && dt <= maxMs) {
        diffs.add(dt);
      }
    }
    if (diffs.isNotEmpty) {
      diffs.sort();
      final mid = diffs.length ~/ 2;
      sampleMedianMs = diffs.length.isOdd
          ? diffs[mid]
          : (diffs[mid - 1] + diffs[mid]) / 2.0;
    }
  }

  final validArrival = measuredArrivalMs != null &&
          measuredArrivalMs >= minMs &&
          measuredArrivalMs <= maxMs
      ? measuredArrivalMs.toDouble()
      : null;

  double? targetMs;
  if (sampleMedianMs != null && validArrival != null) {
    final ratio = validArrival / sampleMedianMs;
    targetMs = (ratio >= 0.5 && ratio <= 2.0)
        ? sampleMedianMs * 0.5 + validArrival * 0.5
        : sampleMedianMs;
  } else {
    targetMs = sampleMedianMs ?? validArrival;
  }

  if (targetMs == null) {
    return (previousEstimateMs ?? fallbackMs).clamp(minMs, maxMs);
  }

  if (previousEstimateMs == null || !previousEstimateMs.isFinite) {
    return targetMs.clamp(minMs, maxMs);
  }

  // Snap quickly when the cadence genuinely changes (e.g. user changed update
  // interval or switched between an SSH host and a faster/slower agent).
  final changeRatio = targetMs / previousEstimateMs;
  if (changeRatio > 1.35 || changeRatio < 0.74) {
    return targetMs.clamp(minMs, maxMs);
  }
  return (previousEstimateMs * 0.6 + targetMs * 0.4).clamp(minMs, maxMs);
}

class _SmoothSlidingChart extends StatefulWidget {
  const _SmoothSlidingChart({
    required this.series,
    required this.times,
    required this.format,
    required this.tooltipFont,
    required this.binaryScale,
    required this.ceiling,
    required this.window,
    required this.bands,
    this.breaks = const {},
    required this.axis,
    required this.areaFill,
    required this.showEndDot,
    required this.animate,
    required this.smooth,
    required this.sliding,
  });

  final List<HistorySeries> series;
  final List<int> times;
  final String Function(double) format;
  final TextStyle tooltipFont;
  final bool binaryScale;
  final double? ceiling;
  final ({int from, int to})? window;
  final List<ChartBand> bands;
  final Set<int> breaks;
  final double axis;
  final bool areaFill;
  final bool showEndDot;
  final bool animate;
  final bool smooth;
  final bool sliding;

  @override
  State<_SmoothSlidingChart> createState() => _SmoothSlidingChartState();
}

class _SmoothSlidingChartState extends State<_SmoothSlidingChart>
    with SingleTickerProviderStateMixin {
  late final AnimationController _slideCtrl;
  final Stopwatch _arrivalWatch = Stopwatch();
  late List<List<List<Offset>>> _seriesRuns;
  late double _bottom;
  late double _top;
  late double _interval;
  late double _gutter;
  late double _minX;
  late double _maxX;
  late int _sampleCount;
  late int _slotCount;
  late bool _useSlidingTrack;
  double? _estimatedIntervalMs;
  int _lastConfiguredIntervalSec = Defaults.updateInterval;
  double _slideStartSteps = 0.0;
  bool _reduceMotion = false;
  double? _pointerLocalX;
  ValueListenable<MotionPref>? _motionListenable;

  @override
  void initState() {
    super.initState();
    _lastConfiguredIntervalSec = _configuredIntervalSeconds();
    if (getIt.isRegistered<SettingStore>()) {
      _motionListenable = Stores.setting.motionPref.listenable()
        ..addListener(_onMotionPrefChanged);
    }
    _recomputeMetrics();
    _estimatedIntervalMs = estimateSlidingIntervalMs(
      times: widget.times,
      fallbackSeconds: _lastConfiguredIntervalSec,
    );
    _slideCtrl = AnimationController(
      vsync: this,
      duration: Duration(milliseconds: _estimatedIntervalMs!.round()),
      value: 1.0,
    );
  }

  bool _readReduceMotion() {
    final systemReduce = context.reduceMotion;
    return getIt.isRegistered<SettingStore>()
        ? Stores.setting.motionPref.fetch().reduces(system: systemReduce)
        : systemReduce;
  }

  void _onMotionPrefChanged() {
    if (!mounted) return;
    final nextReduce = _readReduceMotion();
    if (nextReduce == _reduceMotion) return;
    setState(() {
      _reduceMotion = nextReduce;
      _recomputeMetrics();
      if (!_canAnimateSliding()) {
        _resetSlidingAnimation();
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextReduce = _readReduceMotion();
    if (nextReduce != _reduceMotion) {
      _reduceMotion = nextReduce;
      _recomputeMetrics();
    }
    if (!_canAnimateSliding()) {
      _resetSlidingAnimation();
    }
  }

  @override
  void didUpdateWidget(_SmoothSlidingChart old) {
    super.didUpdateWidget(old);
    final configuredSecs = _configuredIntervalSeconds();
    if (configuredSecs != _lastConfiguredIntervalSec) {
      _lastConfiguredIntervalSec = configuredSecs;
      _estimatedIntervalMs = null;
      _arrivalWatch.reset();
    }

    _recomputeMetrics();
    if (!_canAnimateSliding() || !_useSlidingTrack) {
      _resetSlidingAnimation();
      return;
    }

    final newSteps = _countNewLiveSamples(old);
    if (newSteps > 0) {
      final measuredMs = _arrivalWatch.isRunning
          ? _arrivalWatch.elapsedMilliseconds
          : null;
      _arrivalWatch
        ..reset()
        ..start();
      _estimatedIntervalMs = estimateSlidingIntervalMs(
        times: widget.times,
        fallbackSeconds: configuredSecs,
        measuredArrivalMs: measuredMs,
        previousEstimateMs: _estimatedIntervalMs,
      );
      final remainingSteps = _slideStartSteps * (1.0 - _slideCtrl.value);
      _slideStartSteps = (newSteps + remainingSteps).clamp(
        0.0,
        kSlidingMaxSteps.toDouble(),
      );
      _slideCtrl.duration = Duration(
        milliseconds: _estimatedIntervalMs!.round(),
      );
      _slideCtrl.forward(from: 0.0);
    } else if (_didDatasetReset(old) ||
        (widget.times.isNotEmpty &&
            old.times.isNotEmpty &&
            (widget.times.last != old.times.last ||
                widget.times.first != old.times.first))) {
      _resetSlidingAnimation();
      _estimatedIntervalMs = estimateSlidingIntervalMs(
        times: widget.times,
        fallbackSeconds: configuredSecs,
      );
    }
  }

  @override
  void dispose() {
    _motionListenable?.removeListener(_onMotionPrefChanged);
    _arrivalWatch.stop();
    _slideCtrl.dispose();
    super.dispose();
  }

  void _resetSlidingAnimation() {
    _slideStartSteps = 0.0;
    _arrivalWatch
      ..stop()
      ..reset();
    if (_slideCtrl.isAnimating || _slideCtrl.value != 1.0) {
      _slideCtrl.value = 1.0;
    }
  }

  int _configuredIntervalSeconds() {
    final secs = getIt.isRegistered<SettingStore>()
        ? Stores.setting.serverStatusUpdateInterval.fetch()
        : Defaults.updateInterval;
    return secs > 0 ? secs : Defaults.updateInterval;
  }

  bool _canAnimateSliding() =>
      widget.sliding &&
      widget.axis >= 1 &&
      widget.animate &&
      !_reduceMotion &&
      !Scrollable.recommendDeferredLoadingForContext(context);

  bool _sameSeriesLabels(List<HistorySeries> a, List<HistorySeries> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].label != b[i].label) return false;
    }
    return true;
  }

  bool _didDatasetReset(_SmoothSlidingChart old) {
    if (!_sameSeriesLabels(widget.series, old.series)) return true;
    if (widget.times.isNotEmpty != old.times.isNotEmpty) return true;
    if (widget.times.isNotEmpty && old.times.isNotEmpty) {
      if (widget.times.last < old.times.last ||
          widget.times.first < old.times.first) {
        return true;
      }
    }
    return false;
  }

  int _countNewLiveSamples(_SmoothSlidingChart old) {
    if (widget.bands.isNotEmpty || widget.breaks.isNotEmpty) return 0;
    if (widget.series.isEmpty || old.series.isEmpty) return 0;
    if (!_sameSeriesLabels(widget.series, old.series)) return 0;

    if (widget.times.isNotEmpty && old.times.isNotEmpty) {
      if (widget.window != null && widget.window!.to > widget.times.last) {
        return 0;
      }
      if (widget.times.length < 2) return 0;
      final oldLast = old.times.last;
      final newLast = widget.times.last;
      if (newLast <= oldLast) return 0;
      for (var i = widget.times.length - 2; i >= 0; i--) {
        if (widget.times[i] == oldLast) {
          return (widget.times.length - 1) - i;
        }
        if (widget.times[i] < oldLast) break;
      }
      return 0;
    }

    if (widget.times.isEmpty && old.times.isEmpty) {
      final firstOld = old.series.first.values;
      final firstNew = widget.series.first.values;
      if (firstNew.length < 2) return 0;
      if (firstNew.length > firstOld.length) {
        return firstNew.length - firstOld.length;
      }
      if (firstNew.length == firstOld.length) {
        var anyChanged = false;
        for (var s = 0; s < widget.series.length; s++) {
          final oldVals = old.series[s].values;
          final newVals = widget.series[s].values;
          if (newVals.length != oldVals.length || newVals.length < 2) {
            return 0;
          }
          final sameInstance = identical(newVals, oldVals);
          var changed = false;
          for (var i = 0; i < newVals.length; i++) {
            if (!sameInstance && newVals[i] != oldVals[i]) changed = true;
            if (i < newVals.length - 1 && newVals[i] != oldVals[i + 1]) {
              return 0;
            }
          }
          if (changed) anyChanged = true;
        }
        if (anyChanged) return 1;
      }
    }
    return 0;
  }

  int _computeSampleCount() {
    var maxLen = 0;
    for (final s in widget.series) {
      if (s.values.length > maxLen) maxLen = s.values.length;
    }
    if (widget.times.isNotEmpty) {
      return math.min(maxLen, widget.times.length);
    }
    return maxLen;
  }

  bool _shouldUseSlidingTrack(int sampleCount) {
    if (!widget.sliding ||
        widget.axis < 1 ||
        !widget.animate ||
        _reduceMotion ||
        widget.bands.isNotEmpty ||
        widget.breaks.isNotEmpty) {
      return false;
    }
    if (sampleCount < 2) return false;
    if (widget.window != null &&
        widget.times.isNotEmpty &&
        widget.window!.to > widget.times.last) {
      return false;
    }
    return true;
  }

  void _recomputeMetrics() {
    _sampleCount = _computeSampleCount();
    _useSlidingTrack = _shouldUseSlidingTrack(_sampleCount);
    _slotCount = math.max(StatusHistory.capacity, _sampleCount);

    _seriesRuns = _useSlidingTrack
        ? [
            for (final s in widget.series)
              splitSlidingTrackRuns(
                s.values,
                sampleCount: _sampleCount,
                breaks: widget.breaks,
              ),
          ]
        : [
            for (final s in widget.series)
              splitChartRuns(s.values, widget.times, breaks: widget.breaks),
          ];

    var peak = double.negativeInfinity;
    var trough = double.infinity;
    var dataMinX = double.infinity;
    var dataMaxX = double.negativeInfinity;
    double? firstX;
    var allSameX = true;

    for (final runs in _seriesRuns) {
      for (final run in runs) {
        for (final pt in run) {
          if (pt.dy > peak) peak = pt.dy;
          if (pt.dy < trough) trough = pt.dy;
          if (pt.dx < dataMinX) dataMinX = pt.dx;
          if (pt.dx > dataMaxX) dataMaxX = pt.dx;
          if (firstX == null) {
            firstX = pt.dx;
          } else if (pt.dx != firstX) {
            allSameX = false;
          }
        }
      }
    }

    final scale = niceAxis(
      trough: trough,
      peak: peak,
      binary: widget.binaryScale,
      ceiling: widget.ceiling,
    );
    _bottom = scale.bottom;
    _top = scale.top;
    _interval = scale.interval;
    _gutter = axisWidth(_bottom, _top, _interval, widget.format) * widget.axis;

    if (_useSlidingTrack) {
      _minX = -_slidingVisibleIntervals(_slotCount).toDouble();
      _maxX = 0.0;
      return;
    }

    final w = widget.window;
    if (w != null && w.to > w.from) {
      _minX = w.from.toDouble();
      _maxX = w.to.toDouble();
    } else if (allSameX && firstX != null) {
      _minX = firstX - 1;
      _maxX = firstX + 1;
    } else if (dataMinX.isFinite && dataMaxX.isFinite && dataMaxX > dataMinX) {
      _minX = dataMinX;
      _maxX = dataMaxX;
    } else {
      _minX = 0;
      _maxX = 1;
    }
  }

  void _setPointerX(double? x) {
    if (_pointerLocalX == x) return;
    setState(() => _pointerLocalX = x);
  }

  ({
    double anchorX,
    double anchorY,
    List<({String label, Color color, double x, double y, double value})> items,
  })?
  _resolveTooltip(
    double localX,
    double plotWidth,
    double plotHeight, {
    required double plotMinX,
    required double slideDx,
  }) {
    final spanX = _maxX - plotMinX;
    final spanY = _top - _bottom;
    if (plotWidth <= 0 ||
        plotHeight <= 0 ||
        !spanX.isFinite ||
        spanX <= 0 ||
        !spanY.isFinite ||
        spanY <= 0) {
      return null;
    }

    final adjustedX = localX - slideDx;
    final targetX = plotMinX + (adjustedX / plotWidth) * spanX;
    double? bestX;
    var bestDist = double.infinity;

    for (final runs in _seriesRuns) {
      for (final run in runs) {
        for (final pt in run) {
          final px = ((pt.dx - plotMinX) / spanX) * plotWidth + slideDx;
          if (px < -0.5 || px > plotWidth + 0.5) continue;
          final dist = (pt.dx - targetX).abs();
          if (dist < bestDist) {
            bestDist = dist;
            bestX = pt.dx;
          }
        }
      }
    }
    if (bestX == null) return null;

    final tol = math.max(1e-6, spanX * 0.02);
    final items =
        <({String label, Color color, double x, double y, double value})>[];
    var sumY = 0.0;
    for (var i = 0; i < widget.series.length; i++) {
      Offset? match;
      var matchDist = double.infinity;
      for (final run in _seriesRuns[i]) {
        for (final pt in run) {
          final px = ((pt.dx - plotMinX) / spanX) * plotWidth + slideDx;
          if (px < -0.5 || px > plotWidth + 0.5) continue;
          final d = (pt.dx - bestX).abs();
          if (d <= tol && d < matchDist) {
            matchDist = d;
            match = pt;
          }
        }
      }
      if (match == null) continue;
      final px = ((match.dx - plotMinX) / spanX) * plotWidth + slideDx;
      final py = (1.0 - (match.dy - _bottom) / spanY) * plotHeight;
      sumY += py;
      items.add((
        label: widget.series[i].label,
        color: widget.series[i].color,
        x: px,
        y: py,
        value: match.dy,
      ));
    }
    if (items.isEmpty) return null;
    final anchorX = (((bestX - plotMinX) / spanX) * plotWidth + slideDx)
        .clamp(0.0, plotWidth);
    final anchorY = sumY / items.length;
    return (anchorX: anchorX, anchorY: anchorY, items: items);
  }

  @override
  Widget build(BuildContext context) {
    final textScaler = MediaQuery.textScalerOf(context);
    final labelColor =
        (UIs.text12Grey.color ?? Theme.of(context).colorScheme.onSurfaceVariant)
            .withValues(alpha: widget.axis);

    final chart = LayoutBuilder(
      builder: (context, cons) {
        final totalWidth = cons.maxWidth;
        final totalHeight = cons.maxHeight;
        if (!totalWidth.isFinite ||
            totalWidth <= 0 ||
            !totalHeight.isFinite ||
            totalHeight <= 0) {
          return UIs.placeholder;
        }
        final plotWidth = math.max(1.0, totalWidth - _gutter);
        final useTrack = _useSlidingTrack;
        final spacing = useTrack
            ? slidingTrackSpacing(plotWidth, slotCount: _slotCount)
            : 0.0;

        final plotLayer = RepaintBoundary(
          child: CustomPaint(
            painter: _PlotCurvePainter(
              series: widget.series,
              seriesRuns: _seriesRuns,
              minX: _minX,
              maxX: _maxX,
              bottom: _bottom,
              top: _top,
              smooth: widget.smooth,
              areaFill: widget.areaFill,
              showEndDot: widget.showEndDot,
            ),
            size: Size(plotWidth, totalHeight),
          ),
        );

        final interactive = widget.axis >= 1;

        final Widget slidingPlot = ClipRect(
          clipper: _PlotClipper(clipHorizontal: useTrack),
          child: useTrack
              ? AnimatedBuilder(
                  animation: _slideCtrl,
                  child: plotLayer,
                  builder: (context, child) {
                    final dx = slidingChartOffsetX(
                      spacing,
                      _slideCtrl.value,
                      steps: _slideStartSteps,
                    );
                    return Transform.translate(
                      offset: Offset(dx, 0),
                      child: child,
                    );
                  },
                )
              : plotLayer,
        );

        return Stack(
          clipBehavior: Clip.none,
          children: [
            if (widget.axis > 0)
              Positioned.fill(
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _AxisGridPainter(
                      bottom: _bottom,
                      top: _top,
                      interval: _interval,
                      axis: widget.axis,
                      gutter: _gutter,
                      format: widget.format,
                      labelStyle: UIs.text12Grey.copyWith(color: labelColor),
                      textScaler: textScaler,
                    ),
                  ),
                ),
              ),
            Positioned(
              left: _gutter,
              top: 0,
              right: 0,
              bottom: 0,
              child: slidingPlot,
            ),
            if (interactive)
              Positioned(
                left: _gutter,
                top: 0,
                right: 0,
                bottom: 0,
                child: MouseRegion(
                  onHover: (e) => _setPointerX(e.localPosition.dx),
                  onExit: (_) => _setPointerX(null),
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTapDown: (d) => _setPointerX(d.localPosition.dx),
                    onTapUp: (_) => _setPointerX(null),
                    onTapCancel: () => _setPointerX(null),
                    onHorizontalDragStart: (d) =>
                        _setPointerX(d.localPosition.dx),
                    onHorizontalDragUpdate: (d) =>
                        _setPointerX(d.localPosition.dx),
                    onHorizontalDragEnd: (_) => _setPointerX(null),
                    onHorizontalDragCancel: () => _setPointerX(null),
                    child: _pointerLocalX == null
                        ? const SizedBox.expand()
                        : AnimatedBuilder(
                            animation: _slideCtrl,
                            builder: (context, _) {
                              final slideDx = useTrack
                                  ? slidingChartOffsetX(
                                      spacing,
                                      _slideCtrl.value,
                                      steps: _slideStartSteps,
                                    )
                                  : 0.0;
                              final tooltip = _resolveTooltip(
                                _pointerLocalX!,
                                plotWidth,
                                totalHeight,
                                plotMinX: _minX,
                                slideDx: slideDx,
                              );
                              if (tooltip == null) {
                                return const SizedBox.expand();
                              }
                              return Stack(
                                clipBehavior: Clip.none,
                                children: [
                                  Positioned.fill(
                                    child: CustomPaint(
                                      painter: _TooltipIndicatorPainter(
                                        anchorX: tooltip.anchorX,
                                        items: tooltip.items,
                                        dotBorderColor: Theme.of(
                                          context,
                                        ).colorScheme.surface,
                                      ),
                                    ),
                                  ),
                                  Positioned.fill(
                                    child: CustomSingleChildLayout(
                                      delegate: _TooltipLayoutDelegate(
                                        anchorX: tooltip.anchorX,
                                        anchorY: tooltip.anchorY,
                                      ),
                                      child: Container(
                                        constraints: const BoxConstraints(
                                          maxWidth: 220,
                                        ),
                                        padding: const EdgeInsets.all(5),
                                        decoration: BoxDecoration(
                                          color: const Color(0xE6263238),
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                        ),
                                        child: Column(
                                          mainAxisSize: MainAxisSize.min,
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
                                          children: [
                                            for (final item in tooltip.items)
                                              Text(
                                                '${item.label} ${widget.format(item.value)}',
                                                style: TextStyle(
                                                  fontFamily: widget
                                                      .tooltipFont
                                                      .fontFamily,
                                                  fontFamilyFallback: widget
                                                      .tooltipFont
                                                      .fontFamilyFallback,
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.w600,
                                                  color: Colors.white,
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ),
                                  ),
                                ],
                              );
                            },
                          ),
                  ),
                ),
              ),
          ],
        );
      },
    );

    if (widget.bands.isEmpty || _maxX <= _minX) return chart;
    return buildBandedChart(
      chart,
      bands: widget.bands,
      minX: _minX,
      maxX: _maxX,
      axisWidth: _gutter,
    );
  }
}

class _PlotClipper extends CustomClipper<Rect> {
  const _PlotClipper({required this.clipHorizontal});

  final bool clipHorizontal;

  @override
  Rect getClip(Size size) => clipHorizontal
      ? Rect.fromLTRB(0, -3, size.width, size.height + 3)
      : Rect.fromLTRB(-4, -3, size.width + 4, size.height + 3);

  @override
  bool shouldReclip(_PlotClipper old) => old.clipHorizontal != clipHorizontal;
}

class _AxisGridPainter extends CustomPainter {
  _AxisGridPainter({
    required this.bottom,
    required this.top,
    required this.interval,
    required this.axis,
    required this.gutter,
    required this.format,
    required this.labelStyle,
    required this.textScaler,
  });

  final double bottom;
  final double top;
  final double interval;
  final double axis;
  final double gutter;
  final String Function(double) format;
  final TextStyle labelStyle;
  final TextScaler textScaler;

  @override
  void paint(Canvas canvas, Size size) {
    final spanY = top - bottom;
    if (!spanY.isFinite || spanY <= 0 || !interval.isFinite || interval <= 0) {
      return;
    }

    final gridPaint = Paint()
      ..color = const Color(0xFF585B5E).withValues(alpha: 0.12 * axis)
      ..strokeWidth = 1.0;

    final tickYs = <({double v, double y})>[];
    var ticks = 0;
    for (
      var v = bottom;
      v <= top + interval * 1e-6 && ticks < 32;
      v += interval, ticks++
    ) {
      if (!v.isFinite) break;
      final frac = ((v - bottom) / spanY).clamp(0.0, 1.0);
      final y = size.height * (1.0 - frac);
      canvas.drawLine(Offset(gutter, y), Offset(size.width, y), gridPaint);
      if (gutter > 4) {
        tickYs.add((v: v, y: y));
      }
    }

    if (tickYs.isNotEmpty) {
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(0, -16, math.max(0.0, gutter - 4), size.height + 32),
      );
      for (final tick in tickYs) {
        final painter = TextPainter(
          text: TextSpan(text: format(tick.v), style: labelStyle),
          textDirection: TextDirection.ltr,
          textScaler: textScaler,
          maxLines: 1,
        )..layout();
        final x = math.max(0.0, gutter - 8 - painter.width);
        painter.paint(canvas, Offset(x, tick.y - painter.height / 2));
        painter.dispose();
      }
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_AxisGridPainter old) =>
      old.bottom != bottom ||
      old.top != top ||
      old.interval != interval ||
      old.axis != axis ||
      old.gutter != gutter ||
      old.format != format ||
      old.labelStyle != labelStyle ||
      old.textScaler != textScaler;
}

class _PlotCurvePainter extends CustomPainter {
  _PlotCurvePainter({
    required this.series,
    required this.seriesRuns,
    required this.minX,
    required this.maxX,
    required this.bottom,
    required this.top,
    required this.smooth,
    required this.areaFill,
    required this.showEndDot,
  });

  final List<HistorySeries> series;
  final List<List<List<Offset>>> seriesRuns;
  final double minX;
  final double maxX;
  final double bottom;
  final double top;
  final bool smooth;
  final bool areaFill;
  final bool showEndDot;

  @override
  void paint(Canvas canvas, Size size) {
    final spanX = maxX - minX;
    final spanY = top - bottom;
    if (size.width <= 0 ||
        size.height <= 0 ||
        !spanX.isFinite ||
        spanX <= 0 ||
        !spanY.isFinite ||
        spanY <= 0) {
      return;
    }

    double xFor(double x) => ((x - minX) / spanX) * size.width;
    double yFor(double y) => (1.0 - (y - bottom) / spanY) * size.height;

    final singleSeries = series.length == 1;

    for (var sIdx = 0; sIdx < series.length; sIdx++) {
      final runs = seriesRuns[sIdx];
      if (runs.isEmpty) continue;
      final color = series[sIdx].color;

      final stroke = Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.8
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;

      final fillPaint = singleSeries && areaFill
          ? (Paint()
              ..shader = LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [
                  color.withValues(alpha: 0.20),
                  color.withValues(alpha: 0.0),
                ],
              ).createShader(Rect.fromLTWH(0, 0, size.width, size.height)))
          : null;

      Paint? dotPaint;
      final mappedRuns = [
        for (final run in runs)
          [for (final pt in run) Offset(xFor(pt.dx), yFor(pt.dy))],
      ];

      for (final pts in mappedRuns) {
        if (pts.isEmpty) continue;
        if (pts.length == 1) {
          dotPaint ??= Paint()..color = color;
          canvas.drawCircle(pts.first, showEndDot ? 2.6 : 2.0, dotPaint);
          continue;
        }
        final path = smooth
            ? buildSmoothChartPath(pts)
            : buildStraightChartPath(pts);
        if (fillPaint != null) {
          final area = Path.from(path)
            ..lineTo(pts.last.dx, size.height)
            ..lineTo(pts.first.dx, size.height)
            ..close();
          canvas.drawPath(area, fillPaint);
        }
        canvas.drawPath(path, stroke);
      }

      if (showEndDot && mappedRuns.last.length > 1) {
        dotPaint ??= Paint()..color = color;
        canvas.drawCircle(mappedRuns.last.last, 2.6, dotPaint);
      }
    }
  }

  @override
  bool shouldRepaint(_PlotCurvePainter old) =>
      old.minX != minX ||
      old.maxX != maxX ||
      old.bottom != bottom ||
      old.top != top ||
      old.smooth != smooth ||
      old.areaFill != areaFill ||
      old.showEndDot != showEndDot ||
      !_sameSeriesData(old);

  bool _sameSeriesData(_PlotCurvePainter old) {
    if (old.series.length != series.length ||
        old.seriesRuns.length != seriesRuns.length) {
      return false;
    }
    for (var i = 0; i < series.length; i++) {
      if (old.series[i].color != series[i].color) return false;
      final aRuns = old.seriesRuns[i];
      final bRuns = seriesRuns[i];
      if (aRuns.length != bRuns.length) return false;
      for (var r = 0; r < aRuns.length; r++) {
        final aPts = aRuns[r];
        final bPts = bRuns[r];
        if (aPts.length != bPts.length) return false;
        for (var p = 0; p < aPts.length; p++) {
          if (aPts[p] != bPts[p]) return false;
        }
      }
    }
    return true;
  }
}

class _TooltipIndicatorPainter extends CustomPainter {
  _TooltipIndicatorPainter({
    required this.anchorX,
    required this.items,
    required this.dotBorderColor,
  });

  final double anchorX;
  final List<({String label, Color color, double x, double y, double value})>
  items;
  final Color dotBorderColor;

  @override
  void paint(Canvas canvas, Size size) {
    final linePaint = Paint()
      ..color = const Color(0xFF585B5E).withValues(alpha: 0.35)
      ..strokeWidth = 1.0;
    canvas.drawLine(
      Offset(anchorX, 0),
      Offset(anchorX, size.height),
      linePaint,
    );

    final borderPaint = Paint()
      ..color = dotBorderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;

    for (final item in items) {
      final center = Offset(item.x, item.y);
      canvas.drawCircle(center, 4.0, Paint()..color = item.color);
      canvas.drawCircle(center, 4.0, borderPaint);
    }
  }

  @override
  bool shouldRepaint(_TooltipIndicatorPainter old) {
    if (old.anchorX != anchorX ||
        old.dotBorderColor != dotBorderColor ||
        old.items.length != items.length) {
      return true;
    }
    for (var i = 0; i < items.length; i++) {
      if (old.items[i] != items[i]) return true;
    }
    return false;
  }
}

class _TooltipLayoutDelegate extends SingleChildLayoutDelegate {
  const _TooltipLayoutDelegate({required this.anchorX, required this.anchorY});

  final double anchorX;
  final double anchorY;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final maxX = math.max(0.0, size.width - childSize.width);
    final maxY = math.max(0.0, size.height - childSize.height);
    final dx = (anchorX - childSize.width / 2).clamp(0.0, maxX);
    var dy = anchorY - childSize.height - 10;
    if (dy < 0) dy = anchorY + 10;
    dy = dy.clamp(0.0, maxY);
    return Offset(dx, dy);
  }

  @override
  bool shouldRelayout(_TooltipLayoutDelegate old) =>
      old.anchorX != anchorX || old.anchorY != anchorY;
}
