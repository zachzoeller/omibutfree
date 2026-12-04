/// Turns a spoken reminder ("remind me to call Sam tomorrow at three p m")
/// into a title and a due time, on the phone, with no network.
///
/// Written for speech-to-text output: number words ("three thirty"), split
/// "p m", ordinals ("twelfth"), no punctuation. Times are local.
class ParsedReminder {
  final String title;
  final DateTime? due;
  const ParsedReminder(this.title, this.due);
  @override
  String toString() => 'ParsedReminder($title, $due)';
}

const _units = {
  'zero': 0, 'oh': 0, 'one': 1, 'a': 1, 'an': 1, 'two': 2, 'three': 3, 'four': 4, 'five': 5, 'six': 6,
  'seven': 7, 'eight': 8, 'nine': 9, 'ten': 10, 'eleven': 11, 'twelve': 12, 'thirteen': 13,
  'fourteen': 14, 'fifteen': 15, 'sixteen': 16, 'seventeen': 17, 'eighteen': 18, 'nineteen': 19,
};
const _tens = {'twenty': 20, 'thirty': 30, 'forty': 40, 'fifty': 50};
const _ordinalUnits = {
  'first': 1, 'second': 2, 'third': 3, 'fourth': 4, 'fifth': 5, 'sixth': 6, 'seventh': 7, 'eighth': 8,
  'ninth': 9, 'tenth': 10, 'eleventh': 11, 'twelfth': 12, 'thirteenth': 13, 'fourteenth': 14,
  'fifteenth': 15, 'sixteenth': 16, 'seventeenth': 17, 'eighteenth': 18, 'nineteenth': 19,
  'twentieth': 20, 'thirtieth': 30,
};
const _months = {
  'january': 1, 'february': 2, 'march': 3, 'april': 4, 'may': 5, 'june': 6, 'july': 7,
  'august': 8, 'september': 9, 'october': 10, 'november': 11, 'december': 12,
};
const _weekdays = {
  'monday': DateTime.monday, 'tuesday': DateTime.tuesday, 'wednesday': DateTime.wednesday,
  'thursday': DateTime.thursday, 'friday': DateTime.friday, 'saturday': DateTime.saturday,
  'sunday': DateTime.sunday,
};

/// Rewrites number words as digits: "three thirty" → "3 30",
/// "twenty five" → "25", "twelfth" → "12th", "half an hour" kept.
String _digitize(String s) {
  final words = s.split(' ');
  final out = <String>[];
  for (var i = 0; i < words.length; i++) {
    final w = words[i];
    if (_tens.containsKey(w)) {
      final next = i + 1 < words.length ? words[i + 1] : '';
      final u = _units[next];
      final o = _ordinalUnits[next];
      if (u != null && u >= 1 && u <= 9 && next != 'a' && next != 'an') {
        out.add('${_tens[w]! + u}');
        i++;
      } else if (o != null && o <= 9) {
        out.add('${_tens[w]! + o}th');
        i++;
      } else {
        out.add('${_tens[w]}');
      }
    } else if (_ordinalUnits.containsKey(w)) {
      out.add('${_ordinalUnits[w]}th');
    } else if (_units.containsKey(w) && w != 'a' && w != 'an') {
      out.add('${_units[w]}');
    } else {
      out.add(w);
    }
  }
  return out.join(' ');
}

ParsedReminder parseReminder(String spoken, DateTime now) {
  var s = ' ${spoken.toLowerCase().replaceAll(RegExp(r"[^a-z0-9:' ]"), ' ').replaceAll(RegExp(r'\s+'), ' ').trim()} ';
  s = ' ${_digitize(s.trim())} ';
  s = s
      .replaceAllMapped(RegExp(r' ([ap]) ?\.? ?m\.? '), (m) => ' ${m[1]}m ')
      .replaceAll(' o clock ', ' oclock ')
      .replaceAll(" o'clock ", ' oclock ');
  // "3 pm" may come as "3pm"
  s = s.replaceAllMapped(RegExp(r' (\d{1,2})(am|pm) '), (m) => ' ${m[1]} ${m[2]} ');

  DateTime? day; // a date was named
  int? hour, minute;
  bool? pm; // null = unspecified
  Duration? relative;
  String? partOfDay;

  String take(RegExp re, void Function(RegExpMatch m) use) {
    final m = re.firstMatch(s);
    if (m == null) return s;
    use(m);
    s = s.replaceRange(m.start, m.end, ' ');
    return s;
  }

  // --- relative: "in 20 minutes", "in an hour", "in half an hour", "in 2 hours and 30 minutes"
  take(RegExp(r' in (?:a |an )?half (?:an |a )?hour '), (m) => relative = const Duration(minutes: 30));
  take(RegExp(r' in (?:(\d+)|an?) (minute|minutes|min|mins|hour|hours|hr|hrs|day|days|week|weeks)(?: and (\d+) (minute|minutes))? '), (m) {
    final n = int.tryParse(m[1] ?? '') ?? 1;
    final unit = m[2]!;
    var d = unit.startsWith('min')
        ? Duration(minutes: n)
        : unit.startsWith('h')
            ? Duration(hours: n)
            : unit.startsWith('d')
                ? Duration(days: n)
                : Duration(days: 7 * n);
    if (m[3] != null) d += Duration(minutes: int.parse(m[3]!));
    relative = d;
  });

  // --- days
  final today = DateTime(now.year, now.month, now.day);
  take(RegExp(r' (?:the )?day after tomorrow '), (m) => day = today.add(const Duration(days: 2)));
  take(RegExp(r' tomorrow '), (m) => day = today.add(const Duration(days: 1)));
  take(RegExp(r' tonight '), (m) {
    day ??= today;
    partOfDay = 'night';
  });
  take(RegExp(r' today '), (m) => day ??= today);
  take(RegExp(r' (?:on )?(?:(this|next) )?(monday|tuesday|wednesday|thursday|friday|saturday|sunday) '), (m) {
    final target = _weekdays[m[2]]!;
    var ahead = (target - now.weekday) % 7;
    if (ahead == 0) ahead = 7; // "Friday" said on a Friday means next week
    // "next Friday" is ambiguous in English; the nearest coming one is used.
    day = today.add(Duration(days: ahead));
  });
  take(RegExp(r' (?:on )?(?:the )?(january|february|march|april|may|june|july|august|september|october|november|december) (?:the )?(\d{1,2})(?:st|nd|rd|th)? '), (m) {
    final month = _months[m[1]]!;
    final d = int.parse(m[2]!);
    var date = DateTime(now.year, month, d);
    if (date.isBefore(today)) date = DateTime(now.year + 1, month, d);
    day = date;
  });
  take(RegExp(r' (?:on )?the (\d{1,2})(?:st|nd|rd|th) (?:of (january|february|march|april|may|june|july|august|september|october|november|december) )?'), (m) {
    final d = int.parse(m[1]!);
    var month = m[2] != null ? _months[m[2]]! : now.month;
    var date = DateTime(now.year, month, d);
    if (date.isBefore(today)) date = m[2] != null ? DateTime(now.year + 1, month, d) : DateTime(now.year, month + 1, d);
    day = date;
  });

  // --- parts of the day
  take(RegExp(r' (?:in the |this )(morning|afternoon|evening) '), (m) {
    partOfDay = m[1];
    day ??= today;
  });
  // "tomorrow morning", "monday evening": bare part of day once a day is named
  if (day != null && partOfDay == null) {
    take(RegExp(r' (morning|afternoon|evening|night) '), (m) => partOfDay = m[1] == 'night' ? 'night' : m[1]);
  }
  take(RegExp(r' (?:at )?noon '), (m) {
    hour = 12;
    minute = 0;
    pm = true;
  });
  take(RegExp(r' (?:at )?midnight '), (m) {
    hour = 0;
    minute = 0;
    pm = false;
  });

  // --- clock times: "at 3", "at 3 30", "3:30 pm", "3 oclock", "quarter past 3", "half past 3"
  take(RegExp(r' (?:at )?(quarter|half) (past|to|after) (1[0-2]|0?\d) (?:(am|pm) )?'), (m) {
    final h = int.parse(m[3]!);
    final mins = m[1] == 'quarter' ? 15 : 30;
    if (m[2] == 'to') {
      hour = (h - 1) % 24;
      minute = 60 - mins;
    } else {
      hour = h;
      minute = mins;
    }
    if (m[4] != null) pm = m[4] == 'pm';
  });
  if (hour == null) {
    // With "at" any number is a time; without it, only with am/pm/oclock or h:mm.
    take(RegExp(r' at (1\d|2[0-3]|0?\d)(?::(\d{2})| (\d{2}))?(?: (am|pm|oclock))? '), (m) {
      hour = int.parse(m[1]!);
      minute = int.tryParse(m[2] ?? m[3] ?? '') ?? 0;
      if (m[4] == 'am' || m[4] == 'pm') pm = m[4] == 'pm';
    });
  }
  if (hour == null) {
    take(RegExp(r' (1\d|2[0-3]|0?\d)(?::(\d{2})| (\d{2}))? (am|pm|oclock) '), (m) {
      hour = int.parse(m[1]!);
      minute = int.tryParse(m[2] ?? m[3] ?? '') ?? 0;
      if (m[4] != 'oclock') pm = m[4] == 'pm';
    });
  }
  if (hour == null) {
    take(RegExp(r' (1\d|2[0-3]|0?\d):([0-5]\d) '), (m) {
      hour = int.parse(m[1]!);
      minute = int.parse(m[2]!);
    });
  }

  // --- resolve
  DateTime? due;
  if (relative != null && hour == null && day == null) {
    due = now.add(relative!);
  } else if (hour != null || day != null || partOfDay != null) {
    final base = day ?? today;
    int h, mi;
    if (hour != null && hour! <= 23 && (minute ?? 0) <= 59) {
      h = hour!;
      mi = minute ?? 0;
      if (pm == true && h < 12) h += 12;
      if (pm == false && h == 12) h = 0;
      if (pm == null && h >= 1 && h <= 11) {
        if (partOfDay == 'afternoon' || partOfDay == 'evening' || partOfDay == 'night') {
          h += 12;
        } else if (partOfDay == 'morning') {
          // as said
        } else if (h <= 6) {
          h += 12; // "at 3" means 3 PM
        } else if (day == null) {
          // Today, unspecified, already past in the morning: take the evening.
          final morning = DateTime(base.year, base.month, base.day, h, mi);
          if (!morning.isAfter(now)) h += 12;
        }
      }
    } else {
      // Day named without a time: sensible defaults.
      mi = 0;
      h = switch (partOfDay) { 'morning' => 9, 'afternoon' => 15, 'evening' => 18, 'night' => 20, _ => 9 };
    }
    due = DateTime(base.year, base.month, base.day, h, mi);
    if (relative != null) due = due.add(relative!);
    // A bare time already past today means tomorrow.
    if (day == null && !due.isAfter(now)) due = due.add(const Duration(days: 1));
  }

  // --- title: what's left, minus reminder boilerplate
  var t = s.trim();
  t = t.replaceFirst(
      RegExp(r"^(?:hey omi |ok |okay |please )?(?:set (?:a |an )?reminder (?:to |for )?|remind me (?:to |about |that )?|reminder (?:to |for )?|don't forget (?:to )?|dont forget (?:to )?|i need to |i have to |i should |i've got to |to )"),
      '');
  t = t.replaceAll(RegExp(r' (?:at|on|by|in|for) *$'), '').replaceAll(RegExp(r'^(?:at|on|by|in|for) '), '');
  t = t.replaceAll(RegExp(r'\s+'), ' ').trim();
  t = t.replaceAllMapped(RegExp(r"\bi\b"), (_) => 'I');
  // Matching ran on lowercase; give words back the casing the speech model
  // used ("Call Sam", "Costco"), unless it was all caps.
  if (RegExp(r'[a-z]').hasMatch(spoken)) {
    final original = <String, String>{};
    for (final w in spoken.split(RegExp(r"[^A-Za-z0-9']+"))) {
      if (w.isNotEmpty) original.putIfAbsent(w.toLowerCase(), () => w);
    }
    t = t.split(' ').map((w) => original[w.toLowerCase()] ?? w).join(' ');
  }
  if (t.isNotEmpty) t = t[0].toUpperCase() + t.substring(1);
  return ParsedReminder(t.isEmpty ? spoken.trim() : t, due);
}

/// "Today 3:00 PM", "Tomorrow 9:00 AM", "Fri Dec 11, 9:00 AM".
String formatDue(DateTime due, DateTime now) {
  const days = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  final h = due.hour % 12 == 0 ? 12 : due.hour % 12;
  final time = '$h:${due.minute.toString().padLeft(2, '0')} ${due.hour < 12 ? 'AM' : 'PM'}';
  final today = DateTime(now.year, now.month, now.day);
  final day = DateTime(due.year, due.month, due.day);
  final diff = day.difference(today).inDays;
  if (diff == 0) return 'Today $time';
  if (diff == 1) return 'Tomorrow $time';
  if (diff == -1) return 'Yesterday $time';
  final year = due.year != now.year ? ' ${due.year}' : '';
  return '${days[due.weekday - 1]} ${months[due.month - 1]} ${due.day}$year, $time';
}
