import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

/// The pen colours; [selected] is the ringed one.
class PaintColorPicker extends StatelessWidget {
  final Color selected;
  final ValueChanged<Color> onSelected;

  const PaintColorPicker({
    super.key,
    required this.selected,
    required this.onSelected,
  });

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    final colors = [
      Colors.black,
      Colors.red,
      Colors.blue,
      Colors.green,
      Colors.orange,
      Colors.purple
    ];
    return Row(
      children: colors.map((color) {
        final isSelected = selected == color;
        return GestureDetector(
          onTap: () => onSelected(color),
          child: Container(
            width: 28,
            height: 28,
            margin: const EdgeInsets.symmetric(horizontal: 4),
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
              border: Border.all(
                color:
                    isSelected ? theme.colorScheme.primary : Colors.transparent,
                width: 2,
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}
