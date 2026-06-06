import 'package:flutter/material.dart';

class ModrixBrandMark extends StatelessWidget {
  const ModrixBrandMark({super.key, this.size = 96, this.color});

  final double size;
  final Color? color;

  static const Color accentColor = Color(0xFF00FF88);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final baseColor = color ?? theme.colorScheme.primary;

    return SizedBox.square(
      dimension: size,
      child: CustomPaint(
        painter: _ScaleBrandMarkPainter(
          color: baseColor,
          accentColor: accentColor,
        ),
      ),
    );
  }
}

class _ScaleBrandMarkPainter extends CustomPainter {
  const _ScaleBrandMarkPainter({
    required this.color,
    required this.accentColor,
  });

  final Color color;
  final Color accentColor;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = size.width * 0.055
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fillPaint = Paint()
      ..color = color.withValues(alpha: 0.12)
      ..style = PaintingStyle.fill;

    final body = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        size.width * 0.18,
        size.height * 0.35,
        size.width * 0.64,
        size.height * 0.38,
      ),
      Radius.circular(size.width * 0.07),
    );
    canvas.drawRRect(body, fillPaint);
    canvas.drawRRect(body, paint);

    final display = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        size.width * 0.31,
        size.height * 0.44,
        size.width * 0.38,
        size.height * 0.12,
      ),
      Radius.circular(size.width * 0.035),
    );
    canvas.drawRRect(display, paint);

    final plate = RRect.fromRectAndRadius(
      Rect.fromLTWH(
        size.width * 0.27,
        size.height * 0.19,
        size.width * 0.46,
        size.height * 0.16,
      ),
      Radius.circular(size.width * 0.045),
    );
    canvas.drawRRect(plate, paint);

    final connectorPath = Path()
      ..moveTo(size.width * 0.38, size.height * 0.35)
      ..lineTo(size.width * 0.32, size.height * 0.23)
      ..moveTo(size.width * 0.62, size.height * 0.35)
      ..lineTo(size.width * 0.68, size.height * 0.23);
    canvas.drawPath(connectorPath, paint);

    final zeroPath = Path()
      ..moveTo(size.width * 0.34, size.height * 0.84)
      ..cubicTo(
        size.width * 0.34,
        size.height * 0.77,
        size.width * 0.44,
        size.height * 0.77,
        size.width * 0.44,
        size.height * 0.84,
      )
      ..cubicTo(
        size.width * 0.44,
        size.height * 0.91,
        size.width * 0.34,
        size.height * 0.91,
        size.width * 0.34,
        size.height * 0.84,
      );
    canvas.drawPath(zeroPath, paint);

    final letterPath = Path()
      ..moveTo(size.width * 0.48, size.height * 0.78)
      ..lineTo(size.width * 0.65, size.height * 0.78)
      ..lineTo(size.width * 0.48, size.height * 0.91)
      ..lineTo(size.width * 0.65, size.height * 0.91);
    canvas.drawPath(letterPath, paint);

    canvas.drawCircle(
      Offset(size.width * 0.72, size.height * 0.91),
      size.width * 0.035,
      Paint()..color = accentColor,
    );
  }

  @override
  bool shouldRepaint(covariant _ScaleBrandMarkPainter oldDelegate) {
    return oldDelegate.color != color || oldDelegate.accentColor != accentColor;
  }
}
