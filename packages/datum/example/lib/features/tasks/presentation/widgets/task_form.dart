import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// The two fields of a task. The keyboard's action key moves from the title
/// to the description and submits from there.
class TaskForm extends StatelessWidget {
  const TaskForm({
    super.key,
    required this.titleController,
    required this.descriptionController,
    required this.onSubmitted,
  });

  final TextEditingController titleController;
  final TextEditingController descriptionController;
  final VoidCallback onSubmitted;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        ShadInput(
          controller: titleController,
          placeholder: const Text('Task title...'),
          autofocus: true,
          textInputAction: TextInputAction.next,
        ),
        const SizedBox(height: 8),
        ShadInput(
          controller: descriptionController,
          placeholder: const Text('Description (optional)'),
          textInputAction: TextInputAction.done,
          onSubmitted: (_) => onSubmitted(),
        ),
      ],
    );
  }
}
