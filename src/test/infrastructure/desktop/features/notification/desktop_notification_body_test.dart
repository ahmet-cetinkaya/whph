import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/desktop/features/notification/desktop_notification_service.dart';

void main() {
  const body = 'Task "a <b> & c" is due';

  test('a desktop that reads markup gets the signs escaped', () {
    expect(DesktopNotificationService.linuxBody(body, isReadAsMarkup: true), 'Task "a &lt;b&gt; &amp; c" is due');
  });

  test('a desktop that shows plain text gets the body as it is', () {
    expect(DesktopNotificationService.linuxBody(body, isReadAsMarkup: false), body);
  });
}
