import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/reminder_parser.dart';

void main() {
  // Friday 4 December 2026, 2:00 PM local
  final now = DateTime(2026, 12, 4, 14, 0);
  DateTime at(int d, int h, [int m = 0]) => DateTime(2026, 12, d, h, m);

  void check(String said, String title, DateTime? due) {
    final r = parseReminder(said, now);
    expect(r.title, title, reason: 'title of "$said"');
    expect(r.due, due, reason: 'due of "$said"');
  }

  group('relative times', () {
    test('minutes, hours, half an hour, days', () {
      check('remind me to check the oven in 20 minutes', 'Check the oven', now.add(const Duration(minutes: 20)));
      check('REMIND ME TO CHECK THE OVEN IN TWENTY MINUTES', 'Check the oven', now.add(const Duration(minutes: 20)));
      check('call mom in an hour', 'Call mom', now.add(const Duration(hours: 1)));
      check('move the car in half an hour', 'Move the car', now.add(const Duration(minutes: 30)));
      check('take the pill in 2 hours and 30 minutes', 'Take the pill', now.add(const Duration(hours: 2, minutes: 30)));
      check('renew the passport in three days', 'Renew the passport', now.add(const Duration(days: 3)));
    });
  });

  group('clock times', () {
    test('speech-style numbers and a m / p m', () {
      check('remind me to call sam tomorrow at three p m', 'Call sam', at(5, 15));
      check('call sam tomorrow at 3 30 pm', 'Call sam', at(5, 15, 30));
      check('call sam at 3:45', 'Call sam', at(4, 15, 45));
      check('water the plants at seven a m', 'Water the plants', at(5, 7)); // past today → tomorrow
      check('pick up the kids at five', 'Pick up the kids', at(4, 17)); // bare 1–6 means PM
      check('dentist at nine', 'Dentist', at(4, 21)); // 9 AM passed, 9 PM today
      check('standup tomorrow at nine', 'Standup', at(5, 9));
      check('lunch with dana at noon tomorrow', 'Lunch with dana', at(5, 12));
      check('feed the dog at quarter past six', 'Feed the dog', at(4, 18, 15));
      check('leave at half past four', 'Leave', at(4, 16, 30));
      check('call the bank at 4 oclock', 'Call the bank', at(4, 16));
      check('stretch at twenty five past', 'Stretch at 25 past', null); // no hour: no time
    });

    test('parts of the day', () {
      check('take out the trash tonight', 'Take out the trash', at(4, 20));
      check('take out the trash tonight at 9', 'Take out the trash', at(4, 21));
      check('call grandma tomorrow morning', 'Call grandma', at(5, 9));
      check('pay the sitter monday evening', 'Pay the sitter', at(7, 18));
      check('good morning text to sam', 'Good morning text to sam', null); // no day named: "morning" is just a word
      check('call grandma tomorrow in the morning', 'Call grandma', at(5, 9));
      check('send the invoice this evening', 'Send the invoice', at(4, 18));
      check('book the flight tomorrow afternoon at 2', 'Book the flight', at(5, 14));
    });
  });

  group('dates', () {
    test('weekdays, named dates, ordinals', () {
      check('pay rent on monday', 'Pay rent', at(7, 9));
      check('golf lesson on saturday at 10 am', 'Golf lesson', at(5, 10));
      check('team review friday', 'Team review', at(11, 9)); // said on a Friday: next week
      check('mom birthday december twelfth', 'Mom birthday', at(12, 9));
      check('renew registration on the twenty first', 'Renew registration', at(21, 9));
      check('file taxes on april 15', 'File taxes', DateTime(2027, 4, 15, 9));
      check('pick up the cake the day after tomorrow at 11 am', 'Pick up the cake', at(6, 11));
    });
  });

  group('titles', () {
    test('boilerplate removed, I capitalized, no time kept as a task', () {
      check("don't forget to buy milk", 'Buy milk', null);
      check('set a reminder to email the landlord tomorrow', 'Email the landlord', at(5, 9));
      check('i need to call the vet', 'Call the vet', null);
      check('remind me that i promised sam a ride at 6', 'I promised sam a ride', at(4, 18));
      check('', '', null);
      // Models with real casing: keep names capitalised
      check('Call Sam tomorrow at 3 a.m.', 'Call Sam', at(5, 3));
      check('Remind me to pick up the prescription at Costco tonight.', 'Pick up the prescription at Costco', at(4, 20));
      check('Set a reminder in ten minutes to brush my teeth.', 'Brush my teeth', now.add(const Duration(minutes: 10)));
    });
  });
}
