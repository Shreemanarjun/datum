import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';
import 'package:datum/datum.dart';
import 'package:example/features/tasks/presentation/controllers/sync_streams.dart';
import 'package:example/features/tasks/presentation/widgets/sync_dashboard/sync_dashboard_card.dart';
import 'package:example/features/tasks/data/entities/task.dart';
import 'package:example/data/paint/entity/paint_stroke.dart';
import 'package:example/data/paint/entity/paint_canvas.dart';

/// Comprehensive sync dashboard widget showing data transfer, sync status, and health
class SyncDashboardWidget extends SignalStatefulWidget {
  final String userId;

  const SyncDashboardWidget({
    super.key,
    required this.userId,
  });

  @override
  State<SyncDashboardWidget> createState() => _SyncDashboardWidgetState();
}

class _SyncDashboardWidgetState extends State<SyncDashboardWidget> {
  late final _lastSyncTime = streamSignal(() => lastSyncTime(widget.userId));

  @override
  void dispose() {
    _lastSyncTime.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Each manager's status is a signal: read here, the dashboard rebuilds
    // when any of them changes, and there is no loading or error state.
    final statuses = {
      for (final type in const [Task, PaintStroke, PaintCanvas])
        type: Datum.managerByType(type).statusSignal.value,
    };
    return SyncDashboardCard(
      entityStatuses: statuses,
      lastSyncTime: _lastSyncTime.value.value,
    );
  }
}
