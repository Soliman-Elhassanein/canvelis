import 'package:canvelis/theme/zoom_route.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ticking extends StatefulWidget {
  const _Ticking({super.key, required this.ticks});

  final List<String> ticks;

  @override
  State<_Ticking> createState() => _TickingState();
}

class _TickingState extends State<_Ticking> with SingleTickerProviderStateMixin {
  late final _ticker = createTicker((_) => widget.ticks.add((widget.key! as ValueKey<String>).value));

  @override
  void initState() {
    super.initState();
    _ticker.start();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}

void main() {
  testWidgets('a leaving screen stops ticking while the new one keeps going', (tester) async {
    final ticks = <String>[];
    Widget app(String screen) => MaterialApp(
      home: ZoomSwitcher(zooms: (_) => true, child: _Ticking(key: ValueKey(screen), ticks: ticks)),
    );
    await tester.pumpWidget(app('a'));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpWidget(app('b'));
    ticks.clear();
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(find.byType(_Ticking), findsNWidgets(2), reason: 'still switching');
    expect(ticks, isNot(contains('a')));
    expect(ticks, contains('b'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byType(_Ticking), findsOneWidget);
  });
}
