import 'package:flutter/material.dart';
import 'package:whph/core/application/features/sync/models/sync_relay_invitation.dart';
import 'package:whph/main.dart';
import 'package:whph/presentation/ui/features/sync/constants/sync_translation_keys.dart';
import 'package:whph/presentation/ui/shared/services/abstraction/i_translation_service.dart';

/// Asks for the relay invitation text and returns it once it parses, or `null` when the user cancels. The invitation
/// holds the group token, so the field hides what is typed or pasted.
class RelayInvitationDialog extends StatefulWidget {
  const RelayInvitationDialog({super.key});

  static Future<String?> ask(BuildContext context) =>
      showDialog<String>(context: context, builder: (_) => const RelayInvitationDialog());

  @override
  State<RelayInvitationDialog> createState() => _RelayInvitationDialogState();
}

class _RelayInvitationDialogState extends State<RelayInvitationDialog> {
  final _translationService = container.resolve<ITranslationService>();
  final _controller = TextEditingController();
  bool _invalid = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _controller.text.trim();
    try {
      SyncRelayInvitation.parse(text);
    } on FormatException {
      setState(() => _invalid = true);
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(_translationService.translate(SyncTranslationKeys.relayAddTitle)),
      content: TextField(
        controller: _controller,
        autofocus: true,
        obscureText: true,
        onChanged: (_) {
          if (_invalid) setState(() => _invalid = false);
        },
        onSubmitted: (_) => _submit(),
        decoration: InputDecoration(
          labelText: _translationService.translate(SyncTranslationKeys.relayInvitationLabel),
          errorText: _invalid ? _translationService.translate(SyncTranslationKeys.relayInvitationInvalid) : null,
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(_translationService.translate(SyncTranslationKeys.cancel)),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(_translationService.translate(SyncTranslationKeys.relayAddAction)),
        ),
      ],
    );
  }
}
