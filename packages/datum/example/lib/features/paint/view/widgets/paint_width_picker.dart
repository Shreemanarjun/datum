import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// The pen widths; [selected] is the highlighted one.
class PaintWidthPicker extends StatelessWidget {
  final double selected;
  final ValueChanged<double> onSelected;

  const PaintWidthPicker({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final widths = [2.0, 4.0, 8.0];
    return Row(
      children: widths.map((w) {
        final isSelected = selected == w;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: ShadButton.ghost(
            width: 36,
            height: 36,
            padding: EdgeInsets.zero,
            backgroundColor: isSelected ? theme.colorScheme.accent : null,
            onPressed: () => onSelected(w),
            child: Container(
              width: w + 2,
              height: w + 2,
              decoration: BoxDecoration(
                color: isSelected
                    ? theme.colorScheme.accentForeground
                    : theme.colorScheme.mutedForeground,
                shape: BoxShape.circle,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}
