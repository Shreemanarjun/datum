import 'package:example/data/paint/entity/paint_canvas.dart';
import 'package:example/features/paint/view/widgets/paint_canvas_empty_state.dart';
import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// The paintings under their count and a "New Painting" button, or the empty
/// state when there are none.
class PaintCanvasListBody extends StatelessWidget {
  final List<PaintCanvas> canvases;

  /// Strokes per canvas id; a canvas without an entry has none.
  final Map<String, int> strokeCounts;
  final VoidCallback onCreate;
  final ValueChanged<String> onCanvasSelected;
  final ValueChanged<PaintCanvas> onDelete;

  const PaintCanvasListBody({
    super.key,
    required this.canvases,
    required this.strokeCounts,
    required this.onCreate,
    required this.onCanvasSelected,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context) {
    if (canvases.isEmpty) {
      return PaintCanvasEmptyState(onCreate: onCreate);
    }
    final theme = ShadTheme.of(context);
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              Text(
                '${canvases.length} Painting${canvases.length == 1 ? '' : 's'}',
                style: theme.textTheme.h4,
              ),
              const Spacer(),
              ShadButton.outline(
                onPressed: onCreate,
                leading: const Icon(LucideIcons.plus, size: 16),
                child: const Text('New Painting'),
              ),
            ],
          ),
        ),
        Expanded(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: canvases.length,
            itemBuilder: (context, index) {
              final canvas = canvases[index];
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: ShadCard(
                  padding: EdgeInsets.zero,
                  // Its own Material: the card's background would hide the
                  // tile's ink splash (Flutter asserts on that in debug).
                  child: Material(
                      type: MaterialType.transparency,
                      child: ListTile(
                        leading: Container(
                          width: 48,
                          height: 48,
                          decoration: BoxDecoration(
                            color: theme.colorScheme.primary
                                .withValues(alpha: 0.1),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Icon(
                            LucideIcons.brush,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        title: Text(
                          canvas.title,
                          style: theme.textTheme.p
                              .copyWith(fontWeight: FontWeight.w600),
                        ),
                        subtitle: Text(
                          '${strokeCounts[canvas.id] ?? 0} strokes • Modified ${canvas.modifiedAt.toString().split(' ')[0]}',
                          style: theme.textTheme.muted,
                        ),
                        trailing: _CanvasMenu(onDelete: () => onDelete(canvas)),
                        onTap: () => onCanvasSelected(canvas.id),
                      )),
                ),
              );
            },
          ),
        ),
      ],
    );
  }
}

class _CanvasMenu extends StatelessWidget {
  final VoidCallback onDelete;

  const _CanvasMenu({required this.onDelete});

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<String>(
      onSelected: (value) {
        if (value == 'delete') {
          onDelete();
        }
      },
      itemBuilder: (context) => [
        const PopupMenuItem(
          value: 'delete',
          child: Row(
            children: [
              Icon(LucideIcons.trash2, color: Colors.red, size: 16),
              SizedBox(width: 8),
              Text('Delete'),
            ],
          ),
        ),
      ],
    );
  }
}
