import 'dart:async';

import 'package:acore/acore.dart' show DateTimeHelper;
import 'package:flutter/material.dart';
import 'package:mediatr/mediatr.dart';
import 'package:whph/core/application/features/sync/commands/remove_sync_relay_command.dart';
import 'package:whph/core/application/features/sync/commands/set_sync_relay_command.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_status.dart';
import 'package:whph/core/application/features/sync/models/sync_result_category.dart';
import 'package:whph/core/application/features/sync/models/sync_status.dart';
import 'package:whph/core/application/features/sync/queries/get_sync_relay_status_query.dart';
import 'package:whph/core/application/features/sync/services/sync_progress_tracker.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/features/sync/components/relay_invitation_dialog.dart';
import 'package:whph/presentation/ui/features/sync/constants/sync_translation_keys.dart';
import 'package:whph/presentation/ui/features/sync/utils/sync_result_texts.dart';
import 'package:whph/presentation/ui/shared/constants/app_theme.dart';
import 'package:whph/presentation/ui/shared/utils/async_error_handler.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';

/// The relay of the group on the sync devices page: add it from an invitation, see how its last sessions went,
/// and remove it. Shown only for a device that is in a group.
class SyncRelayCard extends StatefulWidget {
  const SyncRelayCard({super.key});

  @override
  State<SyncRelayCard> createState() => _SyncRelayCardState();
}

class _SyncRelayCardState extends State<SyncRelayCard> {
  final _mediator = container.resolve<Mediator>();
  final _translationService = container.resolve<ITranslationService>();
  final _tracker = container.resolve<SyncProgressTracker>();
  StreamSubscription<SyncStatus>? _trackerSubscription;
  SyncRelayStatus? _status;
  bool _loaded = false;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    // A session that just ended may have changed the status.
    _trackerSubscription = _tracker.changes.where((status) => !status.isSyncing).listen((_) => unawaited(_load()));
  }

  @override
  void dispose() {
    unawaited(_trackerSubscription?.cancel());
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final status = await _mediator.send<GetSyncRelayStatusQuery, SyncRelayStatus?>(GetSyncRelayStatusQuery());
      if (!mounted) return;
      setState(() {
        _status = status;
        _loaded = true;
        _loadFailed = false;
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _loaded = true;
        _loadFailed = true;
      });
    }
  }

  Future<void> _add() async {
    final invitation = await RelayInvitationDialog.ask(context);
    if (invitation == null) return;
    if (!mounted) return;
    await AsyncErrorHandler.execute<void>(
      context: context,
      errorMessage: _translationService.translate(SyncTranslationKeys.relayAddError),
      operation: () => _mediator.send<SetSyncRelayCommand, void>(SetSyncRelayCommand(invitation: invitation)),
      onSuccess: (_) => _load(),
    );
  }

  Future<void> _remove() async {
    final confirmed = await showDialog<bool>(context: context, builder: _buildRemoveDialog);
    if (confirmed != true) return;
    if (!mounted) return;
    await AsyncErrorHandler.execute<void>(
      context: context,
      errorMessage: _translationService.translate(SyncTranslationKeys.relayRemoveError),
      operation: () => _mediator.send<RemoveSyncRelayCommand, void>(RemoveSyncRelayCommand()),
      onSuccess: (_) => _load(),
    );
  }

  Widget _buildRemoveDialog(BuildContext dialogContext) => AlertDialog(
        title: Text(_translationService.translate(SyncTranslationKeys.relayRemoveTitle)),
        content: Text(_translationService.translate(SyncTranslationKeys.relayRemoveDescription)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(_translationService.translate(SyncTranslationKeys.cancel)),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(dialogContext).colorScheme.error),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(_translationService.translate(SyncTranslationKeys.relayRemove)),
          ),
        ],
      );

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: AppTheme.sizeMedium),
      child: Card(
        child: Padding(
          padding: AppTheme.containerPadding,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_translationService.translate(SyncTranslationKeys.relayTitle), style: AppTheme.headlineSmall),
              const SizedBox(height: AppTheme.sizeSmall),
              ..._buildBody(context),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _buildBody(BuildContext context) {
    if (!_loaded) return const [LinearProgressIndicator()];
    if (_loadFailed) return [Text(_translationService.translate(SyncTranslationKeys.relayLoadError))];
    final status = _status;
    if (status == null) return _buildEmpty();
    return _buildConfigured(context, status);
  }

  List<Widget> _buildEmpty() => [
        Text(_translationService.translate(SyncTranslationKeys.relayDescription)),
        const SizedBox(height: AppTheme.sizeSmall),
        OutlinedButton.icon(
          onPressed: _add,
          icon: const Icon(Icons.add),
          label: Text(_translationService.translate(SyncTranslationKeys.relayAdd)),
        ),
      ];

  List<Widget> _buildConfigured(BuildContext context, SyncRelayStatus status) {
    final lastSync = status.lastSuccessfulSync;
    final lastSyncText = lastSync == null
        ? _translationService.translate(SyncTranslationKeys.neverSynced)
        : DateTimeHelper.formatDateTimeMedium(lastSync, locale: Localizations.localeOf(context));
    return [
      Text(status.address, style: AppTheme.bodyMedium),
      Text(
        _translationService.translate(SyncTranslationKeys.relayLastSync, namedArgs: {'time': lastSyncText}),
        style: AppTheme.bodySmall,
      ),
      if (status.lastResult != null) _statusLine(Icons.warning_amber, _resultText(status.lastResult!)),
      if (status.behindOnRelaySources > 0)
        _statusLine(
          Icons.cloud_sync_outlined,
          _translationService.translate(
            SyncTranslationKeys.relayBehind,
            namedArgs: {'count': '${status.behindOnRelaySources}'},
          ),
        ),
      if (status.newKeysPending)
        _statusLine(Icons.vpn_key_outlined, _translationService.translate(SyncTranslationKeys.relayNewKeysPending)),
      const SizedBox(height: AppTheme.sizeSmall),
      TextButton.icon(
        onPressed: _remove,
        icon: const Icon(Icons.delete_outline),
        label: Text(_translationService.translate(SyncTranslationKeys.relayRemove)),
      ),
    ];
  }

  /// A relay that refuses the device is a bad invitation or a rotated token, not a device to pair again.
  String _resultText(SyncResultCategory category) => category == SyncResultCategory.needsRepairing
      ? _translationService.translate(SyncTranslationKeys.relayRefused)
      : SyncResultTexts.categoryText(
          _translationService, category, _translationService.translate(SyncTranslationKeys.relayTitle));

  Widget _statusLine(IconData icon, String text) => Padding(
        padding: const EdgeInsets.only(top: AppTheme.sizeSmall),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: AppTheme.iconSizeSmall),
            const SizedBox(width: AppTheme.sizeSmall),
            Expanded(child: Text(text, style: AppTheme.bodySmall)),
          ],
        ),
      );
}
