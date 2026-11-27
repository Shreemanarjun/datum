import 'package:flutter/material.dart';
import 'package:kaisel/kaisel.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class HomeQuickActions extends StatelessWidget {
  const HomeQuickActions({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Quick Actions', style: theme.textTheme.h4),
        const SizedBox(height: 16),
        Row(
          children: [
            _QuickActionCard(
              title: 'Add New Task',
              icon: LucideIcons.plus,
              onTap: () => context.shell().switchTo(1),
              color: Colors.blue,
            ),
            const SizedBox(width: 16),
            _QuickActionCard(
              title: 'Start Drawing',
              icon: LucideIcons.brush,
              onTap: () => context.shell().switchTo(2),
              color: Colors.purple,
            ),
          ],
        ),
      ],
    );
  }
}

class _QuickActionCard extends StatelessWidget {
  final String title;
  final IconData icon;
  final VoidCallback onTap;
  final Color color;

  const _QuickActionCard({
    required this.title,
    required this.icon,
    required this.onTap,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Expanded(
      child: GestureDetector(
        onTap: onTap,
        child: ShadCard(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(icon, color: color, size: 32),
              const SizedBox(height: 16),
              Text(title,
                  style:
                      theme.textTheme.p.copyWith(fontWeight: FontWeight.w600)),
            ],
          ),
        ),
      ),
    );
  }
}
