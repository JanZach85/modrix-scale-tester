import 'package:flutter/material.dart';

class ModrixBrandMark extends StatelessWidget {
  const ModrixBrandMark({super.key, this.size = 96, this.color});

  final double size;
  final Color? color;

  static const Color accentColor = Color(0xFF00FF88);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final baseColor = color ?? theme.colorScheme.onSurface;

    return SizedBox.square(
      dimension: size,
      child: Center(
        child: RichText(
          textAlign: TextAlign.center,
          text: TextSpan(
            style: TextStyle(
              color: baseColor,
              fontSize: size * 0.64,
              fontWeight: FontWeight.w600,
              height: 1,
            ),
            children: const [
              TextSpan(text: 'z'),
              TextSpan(
                text: '.',
                style: TextStyle(color: accentColor),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
