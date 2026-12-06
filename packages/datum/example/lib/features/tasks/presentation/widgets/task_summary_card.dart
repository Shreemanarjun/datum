import 'package:example/features/tasks/data/entities/task.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:signals_flutter/signals_flutter.dart';

/// How many of [tasks] are pending and completed; nothing while there are
/// none or they are not loaded.
class TaskSummaryCard extends StatelessWidget {
  const TaskSummaryCard({super.key, required this.tasks});

  final AsyncState<List<Task>> tasks;

  @override
  Widget build(BuildContext context) {
    return tasks.maybeMap(
      data: (tasks) {
        if (tasks.isEmpty) return const SizedBox.shrink();
        final completed = tasks.where((t) => t.isCompleted).length;
        final total = tasks.length;
        final pending = total - completed;

        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
          child: Row(
            children: [
              _StatCard(
                title: 'Pending',
                value: pending.toString(),
                color: Colors.blue.shade50,
                textColor: Colors.blue.shade900,
              ),
              const SizedBox(width: 12),
              _StatCard(
                title: 'Completed',
                value: completed.toString(),
                color: Colors.green.shade50,
                textColor: Colors.green.shade900,
              ),
            ],
          ),
        );
      },
      orElse: () => const SizedBox.shrink(),
    );
  }
}

class _StatCard extends StatelessWidget {
  const _StatCard({
    required this.title,
    required this.value,
    required this.color,
    required this.textColor,
  });

  final String title;
  final String value;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: ShadCard(
        backgroundColor: color,
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.bold,
                color: textColor,
              ),
            ),
            const SizedBox(height: 4),
            Text(
              title,
              style: TextStyle(
                fontSize: 14,
                fontWeight: FontWeight.w500,
                color: textColor.withValues(alpha: 0.8),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
