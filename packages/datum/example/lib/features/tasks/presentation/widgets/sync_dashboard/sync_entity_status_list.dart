import 'package:datum/datum.dart';
import 'package:flutter/material.dart';

/// One row per entity type: its name, pending count and status icon.
class SyncEntityStatusList extends StatelessWidget {
  final Map<Type, DatumSyncStatusSnapshot> entityStatuses;

  const SyncEntityStatusList({super.key, required this.entityStatuses});

  @override
  Widget build(BuildContext context) {
    return Column(
      children: entityStatuses.entries.map((entry) {
        final entityType = entry.key;
        final status = entry.value;
        final entityName = _getEntityName(entityType);

        return Container(
          margin: const EdgeInsets.only(bottom: 4),
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: Colors.grey.withValues(alpha: 0.05),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Text(
                entityName,
                style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const Spacer(),
              if (status.pendingOperations > 0)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                  decoration: BoxDecoration(
                    color: Colors.orange.withValues(alpha: 0.2),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Text(
                    '${status.pendingOperations} pending',
                    style: const TextStyle(
                      color: Colors.orange,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              const SizedBox(width: 8),
              Icon(
                _getStatusIcon(status),
                size: 14,
                color: _getStatusColor(status),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }

  Color _getStatusColor(DatumSyncStatusSnapshot status) {
    switch (status.status) {
      case DatumSyncStatus.syncing:
        return Colors.blue;
      case DatumSyncStatus.completed:
        return Colors.green;
      case DatumSyncStatus.failed:
        return Colors.red;
      case DatumSyncStatus.paused:
        return Colors.orange;
      case DatumSyncStatus.cancelled:
        return Colors.grey;
      case DatumSyncStatus.idle:
        return status.pendingOperations > 0 ? Colors.orange : Colors.green;
    }
  }

  IconData _getStatusIcon(DatumSyncStatusSnapshot status) {
    switch (status.status) {
      case DatumSyncStatus.syncing:
        return Icons.sync;
      case DatumSyncStatus.completed:
        return Icons.check_circle;
      case DatumSyncStatus.failed:
        return Icons.error;
      case DatumSyncStatus.paused:
        return Icons.pause;
      case DatumSyncStatus.cancelled:
        return Icons.cancel;
      case DatumSyncStatus.idle:
        return status.pendingOperations > 0
            ? Icons.schedule
            : Icons.check_circle;
    }
  }

  String _getEntityName(Type entityType) {
    final typeName = entityType.toString();
    // Remove generic type parameters if present
    final baseName = typeName.split('<').first;
    // Convert PascalCase to Title Case
    return baseName.replaceAllMapped(
      RegExp(r'([A-Z])'),
      (match) => match.group(1) == baseName[0]
          ? match.group(1)!
          : ' ${match.group(1)!}',
    );
  }
}
