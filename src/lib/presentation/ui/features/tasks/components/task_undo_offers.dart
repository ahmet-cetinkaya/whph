import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:whph/presentation/ui/shared/constants/app_theme.dart';
import 'package:whph/presentation/ui/shared/utils/app_theme_helper.dart';

/// How long a deletion can be undone.
const Duration taskUndoDuration = Duration(seconds: 10);

/// The labels make the tab bar a few pixels taller than its minimum height.
const double _tabBarClearance = kBottomNavigationBarHeight + 8;

/// The Undo messages shown at the bottom of the screen. Each deletion keeps its
/// own for [taskUndoDuration], so a second one does not take away the first.
/// Ctrl+Z (Cmd+Z) undoes the newest.
class TaskUndoOffers {
  static final ValueNotifier<List<_Offer>> _offers = ValueNotifier(const []);
  static OverlayEntry? _entry;

  static void show(OverlayState overlay,
      {required String message, required String undoLabel, required VoidCallback onUndo}) {
    final offer = _Offer(message, undoLabel, onUndo);
    offer.timer = Timer(taskUndoDuration, () => _withdraw(offer));
    _offers.value = [..._offers.value, offer];
    if (_entry != null) return;
    final entry = OverlayEntry(builder: (_) => const _OfferStack());
    _entry = entry;
    overlay.insert(entry);
    HardwareKeyboard.instance.addHandler(_onKey);
  }

  /// Takes every offer off the screen; the deletions stay.
  static void clear() {
    for (final offer in _offers.value) {
      _withdraw(offer);
    }
  }

  static void _accept(_Offer offer) {
    if (!_offers.value.contains(offer)) return;
    _withdraw(offer);
    offer.onUndo();
  }

  static void _withdraw(_Offer offer) {
    offer.timer.cancel();
    _offers.value = [..._offers.value]..remove(offer);
    if (_offers.value.isNotEmpty) return;
    HardwareKeyboard.instance.removeHandler(_onKey);
    _entry?.remove();
    _entry = null;
  }

  static bool _onKey(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    final isUndoShortcut = event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.keyZ &&
        (keyboard.isControlPressed || keyboard.isMetaPressed) &&
        !keyboard.isShiftPressed;
    // In a text field the shortcut undoes typing.
    final isTyping = FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EditableText>() != null;
    if (!isUndoShortcut || isTyping) return false;
    _accept(_offers.value.last);
    return true;
  }
}

class _Offer {
  final String message;
  final String undoLabel;
  final VoidCallback onUndo;
  late final Timer timer;

  _Offer(this.message, this.undoLabel, this.onUndo);
}

class _OfferStack extends StatelessWidget {
  const _OfferStack();

  @override
  Widget build(BuildContext context) {
    // Pages show their tab bar on narrow screens. The keyboard covers that bar, so only the taller one counts.
    final tabBarClearance = AppThemeHelper.isScreenSmallerThan(context, AppTheme.screenMedium) ? _tabBarClearance : 0.0;
    return Positioned(
      left: 0,
      right: 0,
      bottom: math.max(MediaQuery.viewInsetsOf(context).bottom, tabBarClearance),
      child: SafeArea(
        child: ValueListenableBuilder<List<_Offer>>(
          valueListenable: TaskUndoOffers._offers,
          builder: (context, offers, _) => Column(
            mainAxisSize: MainAxisSize.min,
            children: [for (final offer in offers) _OfferCard(key: ObjectKey(offer), offer: offer)],
          ),
        ),
      ),
    );
  }
}

class _OfferCard extends StatelessWidget {
  final _Offer offer;

  const _OfferCard({super.key, required this.offer});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Card(
        color: colors.inverseSurface,
        margin: const EdgeInsets.all(4),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  offer.message,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: colors.onInverseSurface),
                ),
              ),
              TextButton(
                onPressed: () => TaskUndoOffers._accept(offer),
                // Not the accent: the user picks it, and many accents cannot be read on this bar.
                style: TextButton.styleFrom(foregroundColor: colors.onInverseSurface),
                child: Text(offer.undoLabel),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
