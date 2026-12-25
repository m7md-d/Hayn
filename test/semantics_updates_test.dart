import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hayn/app/theme/app_theme.dart';
import 'package:hayn/shared/widgets/bar_tray.dart';
import 'package:hayn/shared/widgets/controls.dart';

// AUD-78: on iOS an update naming a child the engine does not hold empties the
// whole accessibility tree until the app is restarted.

/// What the engine keeps: each node it was sent, with its children.
final _held = <int, List<int>>{};
final _unknown = <String>[];

class _Updates implements ui.SemanticsUpdateBuilder {
  final _real = ui.SemanticsUpdateBuilder();
  final _sent = <int, List<int>>{};

  @override
  ui.SemanticsUpdate build() {
    _held.addAll(_sent);
    _sent.forEach((id, children) {
      for (final child in children) {
        if (!_held.containsKey(child)) _unknown.add('$child of $id');
      }
    });
    // Nodes out of the tree are dropped, as the engine does.
    final live = <int>{};
    void visit(int id) {
      if (live.add(id)) _held[id]?.forEach(visit);
    }

    visit(0);
    _held.removeWhere((id, _) => !live.contains(id));
    return _real.build();
  }

  @override
  dynamic noSuchMethod(Invocation call) {
    final args = call.namedArguments;
    if (call.memberName == #updateNode) {
      _sent[args[#id] as int] = [
        ...args[#childrenInTraversalOrder] as List<int>,
      ];
      return Function.apply(_real.updateNode, const [], args);
    }
    if (call.memberName == #updateCustomAction) {
      return Function.apply(_real.updateCustomAction, const [], args);
    }
    return super.noSuchMethod(call);
  }
}

class _Binding extends AutomatedTestWidgetsFlutterBinding {
  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() => _Updates();
}

void main() {
  _Binding();
  setUp(() {
    _held.clear();
    _unknown.clear();
  });

  Widget app(Widget body) => MaterialApp(
    theme: AppTheme.light,
    home: Scaffold(body: body),
  );

  testWidgets('a bar with a tray fades out and comes back', (tester) async {
    for (final opacity in [1.0, 0.0, 1.0]) {
      await tester.pumpWidget(
        app(
          Opacity(
            opacity: opacity,
            child: const HaynBarTray(
              open: false,
              tray: Text('tray'),
              child: Text('bar'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }
    expect(_held.length, greaterThan(3), reason: 'updates are seen');
    expect(_unknown, isEmpty);
  });

  testWidgets('a page with a slider opens and closes', (tester) async {
    await tester.pumpWidget(app(const Text('home')));
    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          body: HaynValueSlider(
            label: 'quality',
            value: .5,
            min: 0,
            max: 1,
            onChanged: (_) {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    navigator.pop();
    await tester.pumpAndSettle();
    expect(_unknown, isEmpty);
  });
}
