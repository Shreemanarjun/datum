import 'package:example/features/paint/view/widgets/paint_canvas_list_body.dart';
import 'package:example/shared/helper/global_helper.dart';
import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';
import 'package:datum/datum.dart';
import 'package:example/data/paint/entity/paint_canvas.dart';
import 'package:example/data/paint/entity/paint_stroke.dart';
import 'package:example/bootstrap.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

Stream<List<PaintCanvas>> _watchCanvases() {
  final userId = Supabase.instance.client.auth.currentUser?.id;
  if (userId == null) return Stream.value([]);

  return Datum.manager<PaintCanvas>()
      .watchAll(userId: userId, includeInitialData: true)
      .map((canvases) => canvases.where((c) => !c.isDeleted).toList()
        ..sort((a, b) => b.modifiedAt.compareTo(a.modifiedAt)));
}

/// Strokes per canvas, counted from the strokes themselves so the number
/// follows edits made on any device.
Stream<Map<String, int>> _watchStrokeCounts() {
  final userId = Supabase.instance.client.auth.currentUser?.id;
  if (userId == null) return Stream.value({});

  return Datum.manager<PaintStroke>()
      .watchAll(userId: userId, includeInitialData: true)
      .map((strokes) {
    final counts = <String, int>{};
    for (final stroke in strokes) {
      counts.update(stroke.canvasId, (n) => n + 1, ifAbsent: () => 1);
    }
    return counts;
  });
}

class PaintCanvasList extends SignalStatefulWidget {
  final Function(String) onCanvasSelected;

  /// What the list shows: the signed-in user's synced paintings and their
  /// stroke counts unless a test supplies its own.
  final Stream<List<PaintCanvas>> Function() watchCanvases;
  final Stream<Map<String, int>> Function() watchStrokeCounts;

  const PaintCanvasList({
    super.key,
    required this.onCanvasSelected,
    this.watchCanvases = _watchCanvases,
    this.watchStrokeCounts = _watchStrokeCounts,
  });

  @override
  State<PaintCanvasList> createState() => _PaintCanvasListState();
}

class _PaintCanvasListState extends State<PaintCanvasList> with GlobalHelper {
  late final _canvases = streamSignal(widget.watchCanvases);
  late final _strokeCounts = streamSignal(widget.watchStrokeCounts);

  @override
  void dispose() {
    _canvases.dispose();
    _strokeCounts.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Read here, not in the list's item builder: only what `build` reads
    // rebuilds this widget when it changes.
    final strokeCounts = _strokeCounts.value.value ?? const <String, int>{};
    return _canvases.value.map(
      data: (canvases) => PaintCanvasListBody(
        canvases: canvases,
        strokeCounts: strokeCounts,
        onCreate: () => _createNewCanvas(context),
        onCanvasSelected: widget.onCanvasSelected,
        onDelete: (canvas) => _deleteCanvas(context, canvas),
      ),
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (err, stack) => Center(child: Text('Error: $err')),
    );
  }

  Future<void> _createNewCanvas(BuildContext context) async {
    final titleController = TextEditingController(text: 'New Painting');
    final descriptionController = TextEditingController();

    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Create New Painting'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: titleController,
              decoration: const InputDecoration(
                labelText: 'Title',
                hintText: 'Enter painting title',
              ),
            ),
            const SizedBox(height: 16),
            TextField(
              controller: descriptionController,
              decoration: const InputDecoration(
                labelText: 'Description (optional)',
                hintText: 'Enter painting description',
              ),
              maxLines: 3,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Create'),
          ),
        ],
      ),
    );

    if (result == true && titleController.text.isNotEmpty) {
      try {
        final canvas = PaintCanvas.create(
          title: titleController.text.trim(),
          description: descriptionController.text.trim().isEmpty
              ? null
              : descriptionController.text.trim(),
        );

        await Datum.manager<PaintCanvas>()
            .push(item: canvas, userId: canvas.userId);

        if (mounted) showSuccessSnack(child: Text('Created "${canvas.title}"'));

        widget.onCanvasSelected(canvas.id);
      } catch (e) {
        talker.error('Failed to create canvas: $e');
      }
    }
  }

  Future<void> _deleteCanvas(BuildContext context, PaintCanvas canvas) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Delete Painting'),
        content: Text(
            'Are you sure you want to delete "${canvas.title}"? This action cannot be undone.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: ElevatedButton.styleFrom(backgroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      try {
        final deletedCanvas = canvas.copyWith(isDeleted: true) as PaintCanvas;
        await Datum.manager<PaintCanvas>()
            .push(item: deletedCanvas, userId: deletedCanvas.userId);

        if (mounted) showSuccessSnack(child: Text('Deleted "${canvas.title}"'));
      } catch (e) {
        talker.error('Failed to delete canvas: $e');
      }
    }
  }
}
