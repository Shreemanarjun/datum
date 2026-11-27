import 'package:example/features/tasks/presentation/widgets/sync_dashboard_widget.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class HomeSyncStatusSection extends StatelessWidget {
  /// The signed-in user; nothing is shown without one.
  final String? userId;

  const HomeSyncStatusSection({super.key, required this.userId});

  @override
  Widget build(BuildContext context) {
    final userId = this.userId;
    if (userId == null) return const SizedBox.shrink();
    final theme = ShadTheme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text('Sync Health', style: theme.textTheme.h4),
            ShadButton.outline(
              child: const Text('View Logs'),
              onPressed: () {},
            ),
          ],
        ),
        const SizedBox(height: 16),
        SyncDashboardWidget(key: ValueKey(userId), userId: userId),
      ],
    );
  }
}
