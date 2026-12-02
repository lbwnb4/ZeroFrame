import 'package:flutter/material.dart';
import 'package:flutter_hbb/consts.dart';

const remotePlayInk = Color(0xFF20283A);
const remotePlayAmber = Color(0xFFFBB34D);

class RemotePlayWordmark extends StatelessWidget {
  const RemotePlayWordmark({super.key, this.light = false});

  final bool light;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 34,
          height: 34,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: remotePlayAmber,
            borderRadius: BorderRadius.circular(9),
          ),
          child: const Icon(Icons.swap_horiz_rounded,
              size: 25, color: remotePlayInk),
        ),
        const SizedBox(width: 10),
        Text(
          kProductDisplayName,
          style: TextStyle(
            color: light ? Colors.white : colors.onSurface,
            fontSize: 20,
            fontWeight: FontWeight.w800,
            letterSpacing: -.5,
          ),
        ),
      ],
    );
  }
}

class WorkspacePanel extends StatelessWidget {
  const WorkspacePanel({
    super.key,
    required this.icon,
    required this.title,
    required this.child,
  });

  final IconData icon;
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: theme.dividerColor.withOpacity(.35)),
        borderRadius: BorderRadius.circular(12),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: remotePlayAmber.withOpacity(.25),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Icon(icon, size: 19, color: colors.onSurface),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(title,
                      style: theme.textTheme.titleMedium
                          ?.copyWith(fontWeight: FontWeight.w700)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            child,
          ],
        ),
      ),
    );
  }
}
