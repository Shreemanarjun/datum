import 'package:example/features/tasks/data/entities/task.dart';
import 'package:example/features/tasks/presentation/widgets/task_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

void main() {
  final confirmed = <(String, String)>[];

  Future<void> open(WidgetTester tester, {Task? task}) async {
    confirmed.clear();
    await tester.pumpWidget(ShadApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => TaskDialog.show(
              context: context,
              task: task,
              title: task == null ? 'Create Task' : 'Update Task',
              confirmText: task == null ? 'Create' : 'Update',
              onConfirm: (title, description) =>
                  confirmed.add((title, description)),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  // The placeholder is gone once a field has text: find the fields by order.
  Finder field(String placeholder) => find
      .byType(EditableText)
      .at(placeholder == 'Task title...' ? 0 : 1);
  bool confirmEnabled(WidgetTester tester, String label) =>
      tester.widget<ShadButton>(find.widgetWithText(ShadButton, label)).enabled;

  testWidgets(
      'creating a task: no title no create, the action key moves on and submits, the dialog closes cleanly',
      (tester) async {
    await open(tester);
    expect(find.text('Create Task'), findsOneWidget);
    expect(confirmEnabled(tester, 'Create'), isFalse);
    expect(
        tester.widget<EditableText>(field('Task title...')).focusNode.hasFocus,
        isTrue,
        reason: 'the title is ready to type into');

    // Blanks are not a title: neither the button nor the action key creates.
    await tester.enterText(field('Task title...'), '   ');
    await tester.pump();
    expect(confirmEnabled(tester, 'Create'), isFalse);
    await tester.tap(find.text('Create'), warnIfMissed: false);
    await tester.showKeyboard(field('Description (optional)'));
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(find.text('Create Task'), findsOneWidget);
    expect(confirmed, isEmpty);

    await tester.enterText(field('Task title...'), '  Buy milk ');
    await tester.pump();
    expect(confirmEnabled(tester, 'Create'), isTrue);
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    expect(
        tester
            .widget<EditableText>(field('Description (optional)'))
            .focusNode
            .hasFocus,
        isTrue,
        reason: 'next moves to the description');
    await tester.enterText(field('Description (optional)'), 'two litres');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    // Frames of the closing animation still build the fields.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(tester.takeException(), isNull);
    await tester.pumpAndSettle();
    expect(find.text('Create Task'), findsNothing);
    expect(confirmed, [('Buy milk', 'two litres')]);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
      'updating a task: the fields start filled, Cancel changes nothing, Update returns the edit',
      (tester) async {
    final task = Task(
      id: 't1',
      title: 'Old title',
      description: 'old notes',
      createdAt: DateTime(2026),
      modifiedAt: DateTime(2026, 1, 2),
      userId: 'user1',
    );
    await open(tester, task: task);
    expect(find.text('Old title'), findsOneWidget);
    expect(find.text('old notes'), findsOneWidget);
    expect(confirmEnabled(tester, 'Update'), isTrue);

    await tester.enterText(field('Task title...'), 'Thrown away');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Update Task'), findsNothing);
    expect(confirmed, isEmpty);

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Old title'), findsOneWidget,
        reason: 'a cancelled edit is not remembered');
    await tester.enterText(field('Task title...'), 'New title');
    await tester.enterText(field('Description (optional)'), '');
    await tester.pump();
    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    expect(confirmed, [('New title', '')]);
    expect(tester.takeException(), isNull);
  });
}
