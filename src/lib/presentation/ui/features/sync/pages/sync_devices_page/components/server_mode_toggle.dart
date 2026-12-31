import 'package:flutter/material.dart';
import 'package:whph/presentation/ui/shared/constants/app_theme.dart';
import 'package:whph/presentation/ui/shared/components/styled_icon.dart';

/// Server mode toggle card widget for Android platform.
class ServerModeToggle extends StatelessWidget {
  final bool isServerMode;
  final VoidCallback onToggle;
  final String title;
  final String subtitle;
  final String limits;

  /// Set while notifications are denied: the service's Stop button is hidden then.
  final String? notificationsOffWarning;
  final String batterySettingsLabel;
  final VoidCallback onOpenBatterySettings;

  const ServerModeToggle({
    super.key,
    required this.isServerMode,
    required this.onToggle,
    required this.title,
    required this.subtitle,
    required this.limits,
    required this.batterySettingsLabel,
    required this.onOpenBatterySettings,
    this.notificationsOffWarning,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      elevation: 0,
      color: AppTheme.surface1,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppTheme.containerBorderRadius)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SwitchListTile.adaptive(
            value: isServerMode,
            onChanged: (_) => onToggle(),
            title: Text(
              title,
              style: AppTheme.bodyLarge.copyWith(fontWeight: FontWeight.bold),
            ),
            subtitle: Text(
              subtitle,
              style: AppTheme.bodySmall,
            ),
            secondary: StyledIcon(
              isServerMode ? Icons.wifi_tethering : Icons.wifi_tethering_off,
              isActive: isServerMode,
            ),
          ),
          if (notificationsOffWarning case final warning?)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: AppTheme.sizeMedium),
              child: Text(warning, style: AppTheme.bodySmall.copyWith(color: Theme.of(context).colorScheme.error)),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(AppTheme.sizeMedium, AppTheme.sizeSmall, AppTheme.sizeMedium, 0),
            child: Text(limits, style: AppTheme.bodySmall),
          ),
          TextButton(onPressed: onOpenBatterySettings, child: Text(batterySettingsLabel)),
        ],
      ),
    );
  }
}
