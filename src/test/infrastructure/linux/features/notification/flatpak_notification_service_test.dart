import 'package:flutter_test/flutter_test.dart';
import 'package:whph/infrastructure/linux/features/notification/flatpak_notification_service.dart';

/// The text of a notification is read back by the GVariant text parser, so it has to be quoted as that parser expects.
void main() {
  String sent(String title) => FlatpakNotificationService.portalNotification(title: title, body: 'b');

  test('an apostrophe is escaped with a backslash', () {
    expect(sent("Don't forget"), r"{'title': <'Don\'t forget'>, 'body': <'b'>}");
  });

  test('a backslash stays a backslash', () {
    expect(sent(r'C:\new'), r"{'title': <'C:\\new'>, 'body': <'b'>}");
  });

  test('a backslash before an apostrophe cannot end the text', () {
    expect(sent(r"a\'>}"), r"{'title': <'a\\\'>}'>, 'body': <'b'>}");
  });

  test('a backslash at the end does not escape the closing quote', () {
    expect(sent(r'notes\'), r"{'title': <'notes\\'>, 'body': <'b'>}");
  });

  test('a line break is sent as it is', () {
    expect(sent('one\ntwo'), "{'title': <'one\ntwo'>, 'body': <'b'>}");
  });
}
