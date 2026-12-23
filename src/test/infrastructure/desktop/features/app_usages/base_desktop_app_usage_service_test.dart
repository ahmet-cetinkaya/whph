import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/desktop/features/app_usages/abstractions/base_desktop_app_usage_service.dart';

void main() {
  group('BaseDesktopAppUsageService.resolveAppName', () {
    test('uses the process name for a plain window title', () {
      expect(BaseDesktopAppUsageService.resolveAppName('Inbox - Vivaldi,vivaldi-stable'), 'vivaldi-stable');
    });

    test('groups a browser tab whose title contains commas under the process name', () {
      expect(
        BaseDesktopAppUsageService.resolveAppName('Milk, eggs, bread - Shopping list - Vivaldi,vivaldi-stable'),
        'vivaldi-stable',
      );
    });

    test('falls back to the title when the process is unknown', () {
      expect(BaseDesktopAppUsageService.resolveAppName('Notes, draft - Editor,unknown'), 'Editor');
    });

    test('falls back to the title when the process is empty', () {
      expect(BaseDesktopAppUsageService.resolveAppName('Notes - Editor,'), 'Editor');
    });
  });
}
