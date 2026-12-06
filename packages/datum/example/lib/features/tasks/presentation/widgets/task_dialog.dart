import 'package:example/features/tasks/data/entities/task.dart';
import 'package:example/features/tasks/presentation/widgets/task_form.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// Asks for a task's title and description.
class TaskDialog extends StatefulWidget {
  const TaskDialog({
    super.key,
    this.task,
    required this.title,
    required this.confirmText,
  });

  final Task? task;
  final String title;
  final String confirmText;

  /// Shows the dialog; [onConfirm] gets what was entered, unless cancelled.
  static Future<void> show({
    required BuildContext context,
    Task? task,
    required String title,
    required String confirmText,
    required Function(String title, String description) onConfirm,
  }) async {
    final entered = await showShadDialog<(String, String)>(
      context: context,
      builder: (_) =>
          TaskDialog(task: task, title: title, confirmText: confirmText),
    );
    if (entered != null) onConfirm(entered.$1, entered.$2);
  }

  @override
  State<TaskDialog> createState() => _TaskDialogState();
}

class _TaskDialogState extends State<TaskDialog> {
  // Owned here: they live until the closing animation has ended.
  late final _title = TextEditingController(text: widget.task?.title ?? '');
  late final _description =
      TextEditingController(text: widget.task?.description ?? '');

  @override
  void dispose() {
    _title.dispose();
    _description.dispose();
    super.dispose();
  }

  void _confirm() {
    final title = _title.text.trim();
    if (title.isNotEmpty) Navigator.of(context).pop((title, _description.text));
  }

  @override
  Widget build(BuildContext context) {
    return ShadDialog(
      title: Text(widget.title),
      actions: [
        ShadButton.ghost(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        ListenableBuilder(
          listenable: _title,
          builder: (context, _) => ShadButton(
            enabled: _title.text.trim().isNotEmpty,
            onPressed: _confirm,
            child: Text(widget.confirmText),
          ),
        ),
      ],
      child: TaskForm(
        titleController: _title,
        descriptionController: _description,
        onSubmitted: _confirm,
      ),
    );
  }
}
