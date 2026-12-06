import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/pages/home_page.dart';

void main() {
  test('greeting follows the time of day', () {
    expect(greetingFor(DateTime(2026, 12, 5, 4, 59)), 'Good evening');
    expect(greetingFor(DateTime(2026, 12, 5, 5)), 'Good morning');
    expect(greetingFor(DateTime(2026, 12, 5, 12)), 'Good afternoon');
    expect(greetingFor(DateTime(2026, 12, 5, 20, 48)), 'Good evening');
  });

  test('initials', () {
    expect(initialsOf('Zach Zoeller'), 'ZZ');
    expect(initialsOf('  zach  '), 'Z');
    expect(initialsOf('Mary Ann Smith'), 'MS');
    expect(initialsOf(''), '');
  });

  test('live timer is always hh:mm:ss', () {
    expect(formatTimer(const Duration(minutes: 16, seconds: 40)), '00:16:40');
    expect(formatTimer(const Duration(hours: 2, minutes: 3, seconds: 4)), '02:03:04');
    expect(formatTimer(const Duration(seconds: -5)), '00:00:00');
  });
}
