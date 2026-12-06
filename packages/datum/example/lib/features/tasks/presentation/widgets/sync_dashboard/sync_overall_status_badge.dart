import 'package:datum/datum.dart';
import 'package:flutter/material.dart';

/// The one-word state of all entity types together: syncing, issues, pending
/// or synced.
class SyncOverallStatusBadge extends StatelessWidget {
  final Map<Type, DatumSyncStatusSnapshot> entityStatuses;

  const SyncOverallStatusBadge({super.key, required this.entityStatuses});

  @override
  Widget build(BuildContext context) {
    final isAnySyncing = entityStatuses.values
        .any((status) => status.status == DatumSyncStatus.syncing);
    final hasAnyPending =
        entityStatuses.values.any((status) => status.pendingOperations > 0);
    final hasAnyFailed =
        entityStatuses.values.any((status) => status.failedOperations > 0);

    Color color;
    String text;
    IconData icon;

    if (isAnySyncing) {
      color = Colors.blue;
      text = 'Syncing';
      icon = Icons.sync;
    } else if (hasAnyFailed) {
      color = Colors.red;
      text = 'Issues';
      icon = Icons.error;
    } else if (hasAnyPending) {
      color = Colors.orange;
      text = 'Pending';
      icon = Icons.schedule;
    } else {
      color = Colors.green;
      text = 'Synced';
      icon = Icons.check_circle;
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 14, color: color),
          const SizedBox(width: 4),
          Text(
            text,
            style: TextStyle(
              color: color,
              fontSize: 12,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}
