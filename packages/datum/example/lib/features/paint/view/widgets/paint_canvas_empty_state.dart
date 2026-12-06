import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// Shown instead of the list while the user has no paintings.
class PaintCanvasEmptyState extends StatelessWidget {
  final VoidCallback onCreate;

  const PaintCanvasEmptyState({super.key, required this.onCreate});

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Center(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            LucideIcons.palette,
            size: 64,
            color: theme.colorScheme.mutedForeground,
          ),
          const SizedBox(height: 16),
          Text(
            'No paintings yet',
            style: theme.textTheme.h3,
          ),
          const SizedBox(height: 8),
          Text(
            'Create your first painting to get started!',
            style: theme.textTheme.muted,
          ),
          const SizedBox(height: 24),
          ShadButton(
            onPressed: onCreate,
            leading: const Icon(LucideIcons.plus, size: 16),
            child: const Text('Create New Painting'),
          ),
        ],
      ),
    );
  }
}
