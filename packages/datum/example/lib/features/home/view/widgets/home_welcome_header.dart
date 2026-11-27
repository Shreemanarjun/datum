import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

class HomeWelcomeHeader extends StatelessWidget {
  /// The signed-in user's email; they are greeted by the part before the `@`.
  final String? email;

  const HomeWelcomeHeader({super.key, required this.email});

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Welcome back, ${email?.split('@').first ?? 'Explorer'}! 👋',
          style: theme.textTheme.h3,
        ),
        const SizedBox(height: 8),
        Text(
          'Here is what is happening with your data sync today.',
          style: theme.textTheme.muted,
        ),
      ],
    );
  }
}
