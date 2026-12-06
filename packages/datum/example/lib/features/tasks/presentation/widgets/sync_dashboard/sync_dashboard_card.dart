import 'package:datum/datum.dart';
import 'package:example/features/tasks/presentation/widgets/sync_dashboard/sync_entity_status_list.dart';
import 'package:example/features/tasks/presentation/widgets/sync_dashboard/sync_info_card.dart';
import 'package:example/features/tasks/presentation/widgets/sync_dashboard/sync_metric_card.dart';
import 'package:example/features/tasks/presentation/widgets/sync_dashboard/sync_overall_status_badge.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// The dashboard itself: totals, last sync, health and one row per entity
/// type, from the statuses its parent read.
class SyncDashboardCard extends StatelessWidget {
  final Map<Type, DatumSyncStatusSnapshot> entityStatuses;
  final DateTime? lastSyncTime;

  const SyncDashboardCard({
    super.key,
    required this.entityStatuses,
    required this.lastSyncTime,
  });

  @override
  Widget build(BuildContext context) {
    final lastSyncTime = this.lastSyncTime;
    // Calculate aggregate metrics
    final totalSynced = entityStatuses.values
        .fold<int>(0, (sum, status) => sum + status.syncedCount);
    final totalPending = entityStatuses.values
        .fold<int>(0, (sum, status) => sum + status.pendingOperations);
    final totalConflicts = entityStatuses.values
        .fold<int>(0, (sum, status) => sum + status.conflictsResolved);
    final totalFailed = entityStatuses.values
        .fold<int>(0, (sum, status) => sum + status.failedOperations);

    // Get overall health status
    final overallHealth = _calculateOverallHealth(entityStatuses);

    return Card(
      elevation: 4,
      margin: const EdgeInsets.all(16),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Header
            Row(
              children: [
                const Icon(Icons.dashboard, size: 24, color: Colors.blue),
                const SizedBox(width: 8),
                const Text(
                  'Sync Dashboard',
                  style: TextStyle(
                    fontSize: 20,
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                SyncOverallStatusBadge(entityStatuses: entityStatuses),
              ],
            ),
            const SizedBox(height: 16),

            // Sync Operations Section
            const _SectionHeader('Sync Operations'),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: SyncMetricCard(
                    title: 'Synced',
                    value: totalSynced.toString(),
                    icon: Icons.check_circle,
                    color: Colors.green,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SyncMetricCard(
                    title: 'Pending',
                    value: totalPending.toString(),
                    icon: Icons.schedule,
                    color: totalPending > 0 ? Colors.orange : Colors.grey,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: SyncMetricCard(
                    title: 'Conflicts',
                    value: totalConflicts.toString(),
                    icon: Icons.warning,
                    color: totalConflicts > 0 ? Colors.amber : Colors.grey,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SyncMetricCard(
                    title: 'Failed',
                    value: totalFailed.toString(),
                    icon: Icons.error,
                    color: totalFailed > 0 ? Colors.red : Colors.grey,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),

            // Status Information Section
            const _SectionHeader('Status Information'),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: SyncInfoCard(
                    title: 'Last Sync',
                    value: lastSyncTime != null
                        ? _formatLastSync(lastSyncTime)
                        : 'Never',
                    icon: Icons.access_time,
                    color: Colors.blue,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: SyncInfoCard(
                    title: 'Health',
                    value: _getHealthStatusText(overallHealth),
                    icon: Icons.health_and_safety,
                    color: _getHealthColor(overallHealth),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),

            // Entity Status Section
            const _SectionHeader('Entity Status'),
            const SizedBox(height: 8),
            SyncEntityStatusList(entityStatuses: entityStatuses),
          ],
        ),
      ),
    );
  }

  DatumSyncHealth _calculateOverallHealth(
      Map<Type, DatumSyncStatusSnapshot> entityStatuses) {
    // Return the worst health status among all entities
    final healthStatuses =
        entityStatuses.values.map((status) => status.health.status).toList();

    if (healthStatuses.contains(DatumSyncHealth.error)) {
      return DatumSyncHealth.error;
    } else if (healthStatuses.contains(DatumSyncHealth.degraded)) {
      return DatumSyncHealth.degraded;
    } else if (healthStatuses.contains(DatumSyncHealth.offline)) {
      return DatumSyncHealth.offline;
    } else if (healthStatuses.contains(DatumSyncHealth.pending)) {
      return DatumSyncHealth.pending;
    } else if (healthStatuses.contains(DatumSyncHealth.syncing)) {
      return DatumSyncHealth.syncing;
    } else {
      return DatumSyncHealth.healthy;
    }
  }

  String _formatLastSync(DateTime dateTime) {
    final now = DateTime.now();
    final difference = now.difference(dateTime);

    if (difference.inDays > 0) {
      return '${difference.inDays}d ago';
    } else if (difference.inHours > 0) {
      return '${difference.inHours}h ago';
    } else if (difference.inMinutes > 0) {
      return '${difference.inMinutes}m ago';
    } else {
      return 'Just now';
    }
  }

  String _getHealthStatusText(DatumSyncHealth health) {
    switch (health) {
      case DatumSyncHealth.healthy:
        return 'Healthy';
      case DatumSyncHealth.syncing:
        return 'Syncing';
      case DatumSyncHealth.pending:
        return 'Pending';
      case DatumSyncHealth.degraded:
        return 'Degraded';
      case DatumSyncHealth.offline:
        return 'Offline';
      case DatumSyncHealth.error:
        return 'Error';
    }
  }

  Color _getHealthColor(DatumSyncHealth health) {
    switch (health) {
      case DatumSyncHealth.healthy:
        return Colors.green;
      case DatumSyncHealth.syncing:
        return Colors.blue;
      case DatumSyncHealth.pending:
        return Colors.orange;
      case DatumSyncHealth.degraded:
        return Colors.amber;
      case DatumSyncHealth.offline:
        return Colors.grey;
      case DatumSyncHealth.error:
        return Colors.red;
    }
  }
}

class _SectionHeader extends StatelessWidget {
  final String title;

  const _SectionHeader(this.title);

  @override
  Widget build(BuildContext context) {
    return Text(
      title,
      style: TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: ShadTheme.of(context).colorScheme.foreground,
      ),
    );
  }
}
