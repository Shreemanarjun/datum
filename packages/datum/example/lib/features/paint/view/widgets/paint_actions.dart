import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// Undo, redo and clear. A button without a callback does nothing; with
/// [enabled] false all three are greyed out (the strokes are not loaded).
class PaintActions extends StatelessWidget {
  final VoidCallback? onUndo;
  final VoidCallback? onRedo;
  final VoidCallback? onClear;
  final bool enabled;

  const PaintActions({
    super.key,
    this.onUndo,
    this.onRedo,
    this.onClear,
    this.enabled = true,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        ShadButton.ghost(
          enabled: enabled,
          onPressed: onUndo,
          child: const Icon(LucideIcons.undo2, size: 20),
        ),
        ShadButton.ghost(
          enabled: enabled,
          onPressed: onRedo,
          child: const Icon(LucideIcons.redo2, size: 20),
        ),
        ShadButton.ghost(
          enabled: enabled,
          onPressed: onClear,
          child: const Icon(LucideIcons.trash2, size: 20),
        ),
      ],
    );
  }
}
