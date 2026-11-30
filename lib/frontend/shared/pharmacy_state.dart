import 'dart:async';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/material.dart';

import '../../backend/notifications/android_reminders.dart';
import '../../backend/storage/pharmacy_database.dart';

const units = ['таб.', 'мл', 'мг', 'МЕ', 'амп.', 'шт'];
const categories = [
  'Обезболивающее',
  'Витамины',
  'От кашля',
  'Антисептик',
  'Другое',
];

enum StorageKind {
  home('Дом', Icons.home_outlined),
  car('Машина', Icons.directions_car_outlined),
  work('Работа', Icons.work_outline),
  bag('Сумка', Icons.shopping_bag_outlined);

  const StorageKind(this.label, this.icon);

  final String label;
  final IconData icon;

  static StorageKind fromName(String name) {
    final lower = name.toLowerCase();
    if (RegExp('машин|авто|бардач').hasMatch(lower)) return car;
    if (RegExp('работ|офис').hasMatch(lower)) return work;
    if (RegExp('сумк|рюкзак|портфел').hasMatch(lower)) return bag;
    return home;
  }
}

class StoragePlace {
  StoragePlace(this.name, this.kind);

  final String name;
  final StorageKind kind;

  IconData get icon => kind.icon;
}

class IntakePlan {
  IntakePlan(this.amount, this.unit, this.frequency, this.when, this.times);

  final int amount;
  final String unit;
  final int frequency;
  final String when;
  final List<TimeOfDay> times;
}

class Medicine {
  Medicine({
    required this.place,
    required this.name,
    required this.ingredient,
    required this.category,
    required this.form,
    required this.unit,
    required this.pack,
    required this.remaining,
    required this.purchased,
    required this.expires,
    this.plan,
    this.intakeStart,
    DateTime? lastActivity,
  }) : lastActivity = lastActivity ?? DateTime.now();

  final StoragePlace place;
  final String name;
  final String ingredient;
  final String category;
  final String form;
  final String unit;
  final double pack;
  final DateTime purchased;
  final DateTime expires;
  double remaining;
  IntakePlan? plan;
  DateTime? intakeStart;
  DateTime lastActivity;
  DateTime? _intakesThrough;
  late int _id;

  bool get expiring => !expires.isAfter(
    DateUtils.dateOnly(DateTime.now()).add(const Duration(days: 14)),
  );
}

String quantity(double value) => value == value.roundToDouble()
    ? value.toStringAsFixed(0)
    : value
          .toStringAsFixed(2)
          .replaceFirst(RegExp(r'0$'), '')
          .replaceAll('.', ',');

double? parseQuantity(String? value) {
  final input = value?.trim() ?? '';
  if (!RegExp(r'^\d{1,7}([.,]\d{1,2})?$').hasMatch(input)) return null;
  final parsed = double.parse(input.replaceAll(',', '.'));
  if (parsed > 1000000) return null;
  return parsed;
}

class ShoppingItem {
  ShoppingItem(this.name, this.reason, this.amount, {required this.medicine});

  final String name;
  final String reason;
  final String amount;
  final Medicine medicine;
  bool bought = false;
}

enum ReminderKind { expiry, restock, review }

class PharmacyReminder {
  const PharmacyReminder(
    this.id,
    this.title,
    this.body,
    this.kind,
    this.when,
    this.read,
  );

  final String id;
  final String title;
  final String body;
  final ReminderKind kind;
  final DateTime when;
  final bool read;
}

class PharmacyState extends ChangeNotifier {
  PharmacyState({
    PharmacyDatabase? database,
    AndroidReminders? system,
    Map<String, dynamic>? snapshot,
    DateTime Function()? clock,
  }) : _database = database,
       _system = system,
       _clock = clock ?? DateTime.now {
    if (snapshot != null) _restore(snapshot);
  }

  final PharmacyDatabase? _database;
  final AndroidReminders? _system;
  final DateTime Function() _clock;
  Timer? _intakeTimer;
  bool _active = false;
  final places = <StoragePlace>[];
  final medicines = <Medicine>[];
  final shopping = <ShoppingItem>[];
  final _read = <String>{};
  Future<void> _updates = Future.value();
  ThemeMode theme = ThemeMode.system;
  bool tilt = true;
  bool remindersEnabled = false;
  bool permissionDenied = false;
  bool saveFailed = false;
  bool _requesting = false;
  bool _disposed = false;
  int _libraryRevision = 0;
  int _nextMedicineId = 0;

  Iterable<PharmacyReminder> get reminders {
    final now = _clock();
    return _datedReminders.where((item) => !item.when.isAfter(now)).toList()
      ..sort((a, b) => b.when.compareTo(a.when));
  }

  Iterable<PharmacyReminder> get _datedReminders sync* {
    final pending = shopping
        .where((item) => !item.bought)
        .map((item) => item.medicine)
        .toSet();
    for (final medicine in medicines) {
      final id = medicine._id;
      final expiry = medicine.expires;
      final due = DateTime(expiry.year, expiry.month, expiry.day - 14, 9);
      final expiryId = 'expiry:$id:${expiry.toIso8601String()}';
      yield PharmacyReminder(
        expiryId,
        'Проверьте срок годности',
        medicine.name,
        ReminderKind.expiry,
        due,
        _read.contains(expiryId),
      );

      final last = medicine.lastActivity;
      final check = DateTime(last.year, last.month, last.day + 30, 9);
      final reviewId = 'review:$id:${last.toIso8601String()}';
      if (medicine.remaining > 0 && check.isBefore(expiry)) {
        yield PharmacyReminder(
          reviewId,
          'Проверьте остаток',
          medicine.name,
          ReminderKind.review,
          check,
          _read.contains(reviewId),
        );
      }
      final stockId = 'restock:$id';
      if (medicine.plan != null && pending.contains(medicine)) {
        yield PharmacyReminder(
          stockId,
          'Пора пополнить запас',
          medicine.name,
          ReminderKind.restock,
          last,
          _read.contains(stockId),
        );
      }
    }
  }

  List<Map<String, Object>> _events() {
    final now = _clock();
    final events = <Map<String, Object>>[
      for (final reminder in _datedReminders)
        if (reminder.kind != ReminderKind.restock)
          {
            'id': reminder.id,
            'title': reminder.title,
            'body': reminder.body,
            'due': reminder.when.millisecondsSinceEpoch,
          },
      for (final item in shopping)
        {
          'id': 'restock:${item.medicine._id}',
          'title': 'Пора пополнить запас',
          'body': item.name,
          'due': item.medicine.lastActivity.millisecondsSinceEpoch,
          'muted': item.bought || item.medicine.plan == null,
        },
      for (final medicine in medicines)
        if (medicine.plan case final IntakePlan plan
            when medicine.remaining > 0 &&
                medicine.expires.isAfter(DateUtils.dateOnly(now)))
          for (final time in plan.times)
            {
              'id': 'intake:${medicine._id}:${time.hour}:${time.minute}',
              'title': 'Напоминание о приёме',
              'body': '${medicine.name} · ${plan.amount} ${plan.unit}',
              'hour': time.hour,
              'minute': time.minute,
              if (medicine.intakeStart case final DateTime start)
                'from': start.millisecondsSinceEpoch,
              'until': medicine.expires.millisecondsSinceEpoch,
            },
    ];
    if (_libraryRevision != 0) {
      for (final event in events) {
        event['id'] = '$_libraryRevision.${event['id']}';
      }
    }
    return events;
  }

  void addPlace(StoragePlace place) {
    places.add(place);
    _commit();
  }

  void removePlace(StoragePlace place) {
    if (!places.remove(place)) return;
    final removed = medicines
        .where((medicine) => medicine.place == place)
        .toSet();
    final ids = removed.map((medicine) => '${medicine._id}').toSet();
    medicines.removeWhere(removed.contains);
    shopping.removeWhere((item) => removed.contains(item.medicine));
    _read.removeWhere((id) => ids.contains(id.split(':').elementAtOrNull(1)));
    _commit();
  }

  void saveMedicine(
    Medicine medicine,
    IntakePlan? plan, {
    DateTime? intakeStart,
  }) {
    final now = _clock();
    final isNew = !medicines.contains(medicine);
    final previous = medicine.plan;
    if (!isNew) _applyScheduledIntakes(now);
    final chosenStart = intakeStart ?? medicine.intakeStart;
    if (isNew) {
      medicine._id = _nextMedicineId++;
      medicines.add(medicine);
    }
    if (plan != null && chosenStart == null) {
      medicine.intakeStart = DateUtils.dateOnly(now);
      medicine._intakesThrough = now;
    } else {
      medicine.intakeStart = chosenStart;
      final changed =
          previous != null &&
          (plan == null ||
              previous.amount != plan.amount ||
              previous.unit != plan.unit ||
              !setEquals(previous.times.toSet(), plan.times.toSet()));
      if (changed || (previous == null && medicine._intakesThrough != null)) {
        // An edited or restarted plan only applies prospectively.
        if (medicine._intakesThrough == null ||
            medicine._intakesThrough!.isBefore(now)) {
          medicine._intakesThrough = now;
        }
      }
    }
    medicine.plan = plan;
    _checkStock(medicine);
    _commit();
  }

  DateTime _slot(DateTime day, TimeOfDay time, [int dayOffset = 0]) => DateTime(
    day.year,
    day.month,
    day.day + dayOffset,
    time.hour,
    time.minute,
  );

  // Count civil dates independently of elapsed hours across clock changes.
  DateTime _civilDate(DateTime date) =>
      DateTime.utc(date.year, date.month, date.day);

  bool _applyScheduledIntakes(DateTime now) {
    var changed = false;
    for (final medicine in medicines) {
      final plan = medicine.plan;
      if (plan == null) continue;
      final start = medicine.intakeStart;
      if (start == null) {
        // Older libraries store current stock without any accounting history.
        medicine.intakeStart = DateUtils.dateOnly(now);
        medicine._intakesThrough = now;
        changed = true;
        continue;
      }
      if (plan.unit != medicine.unit ||
          plan.times.isEmpty ||
          medicine.remaining <= 0) {
        continue;
      }
      final beforeStart = start.subtract(const Duration(milliseconds: 1));
      final through = medicine._intakesThrough;
      final after = through != null && through.isAfter(beforeStart)
          ? through
          : beforeStart;
      final expiry = medicine.expires.subtract(const Duration(milliseconds: 1));
      final end = now.isBefore(expiry) ? now : expiry;
      if (!end.isAfter(after)) continue;
      var doses = 0;
      DateTime? lastDue;
      for (final time in plan.times) {
        var first = _slot(after, time);
        if (!first.isAfter(after)) first = _slot(after, time, 1);
        var last = _slot(end, time);
        if (last.isAfter(end)) last = _slot(end, time, -1);
        if (first.isAfter(last)) continue;
        doses += _civilDate(last).difference(_civilDate(first)).inDays + 1;
        if (lastDue == null || last.isAfter(lastDue)) lastDue = last;
      }
      if (lastDue == null) continue;
      final remaining = medicine.remaining - doses * plan.amount;
      medicine.remaining = remaining <= 0
          ? 0
          : double.parse(remaining.toStringAsFixed(2));
      medicine._intakesThrough = end;
      if (lastDue.isAfter(medicine.lastActivity)) {
        medicine.lastActivity = lastDue;
      }
      _checkStock(medicine);
      changed = true;
    }
    return changed;
  }

  void _scheduleIntakeRefresh(DateTime now) {
    _intakeTimer?.cancel();
    if (!_active) return;
    DateTime? next;
    for (final medicine in medicines) {
      final plan = medicine.plan;
      final start = medicine.intakeStart;
      if (plan == null ||
          start == null ||
          plan.unit != medicine.unit ||
          medicine.remaining <= 0) {
        continue;
      }
      final through = medicine._intakesThrough;
      final after = through != null && through.isAfter(now) ? through : now;
      for (final time in plan.times) {
        var candidate = _slot(start.isAfter(after) ? start : after, time);
        if (!candidate.isAfter(after)) candidate = _slot(after, time, 1);
        if (candidate.isBefore(medicine.expires) &&
            (next == null || candidate.isBefore(next))) {
          next = candidate;
        }
      }
    }
    if (next != null) _intakeTimer = Timer(next.difference(now), refresh);
  }

  void _checkStock(Medicine medicine) {
    if (medicine.plan == null || medicine.remaining > medicine.pack / 2) return;
    if (shopping.any((item) => item.medicine == medicine)) return;
    shopping.add(
      ShoppingItem(
        medicine.name,
        'Осталась половина упаковки или меньше',
        '1 уп.',
        medicine: medicine,
      ),
    );
  }

  bool consume(Medicine medicine, double amount) {
    final now = _clock();
    final updated = _applyScheduledIntakes(now);
    if (!amount.isFinite || amount <= 0 || amount > medicine.remaining) {
      if (updated) _commit();
      return false;
    }
    medicine.remaining = double.parse(
      (medicine.remaining - amount).toStringAsFixed(2),
    );
    medicine.lastActivity = now;
    _checkStock(medicine);
    _commit();
    return true;
  }

  void toggleBought(ShoppingItem item) {
    item.bought = !item.bought;
    _commit();
  }

  void markRead(PharmacyReminder reminder) {
    _read.add(reminder.id);
    _commit();
  }

  void setTheme(ThemeMode value) {
    theme = value;
    _commit();
  }

  void setTilt(bool value) {
    tilt = value;
    _commit();
  }

  Future<void> setReminders(bool value) async {
    if (_requesting) return;
    if (value && _system != null) {
      _requesting = true;
      try {
        if (!await _system.requestPermission()) {
          if (!_disposed) {
            permissionDenied = true;
            notifyListeners();
          }
          return;
        }
      } finally {
        _requesting = false;
      }
    }
    if (_disposed) return;
    permissionDenied = false;
    remindersEnabled = value;
    _commit();
  }

  Future<void> openNotificationSettings() async {
    await _system?.openSettings();
  }

  void refresh() {
    if (_disposed) return;
    _active = true;
    _commit(save: false);
  }

  void pause() {
    _active = false;
    _intakeTimer?.cancel();
  }

  void retrySave() => _commit();

  void _commit({bool save = true}) {
    final now = _clock();
    final updated = _applyScheduledIntakes(now);
    _scheduleIntakeRefresh(now);
    notifyListeners();
    if (_database == null && _system == null) return;
    final snapshot = save || updated ? _snapshot() : null;
    _enqueue(() async {
      if (snapshot != null) await _save(snapshot);
      await _updateReminders();
    }).ignore();
  }

  Future<void> _enqueue(
    Future<void> Function() work, {
    bool reportFailure = true,
  }) {
    final operation = _updates.then((_) => work());
    _updates = operation.catchError((Object error, StackTrace stack) {
      if (reportFailure) _reportStorageError(error, stack);
    });
    return operation;
  }

  Future<void> _save(Map<String, dynamic> snapshot) async {
    try {
      await _database?.save(snapshot);
      _setSaveFailure(false);
    } catch (_) {
      _setSaveFailure(true);
      rethrow;
    }
  }

  void _setSaveFailure(bool failed) {
    if (saveFailed == failed) return;
    saveFailed = failed;
    if (!_disposed) notifyListeners();
  }

  void _reportStorageError(Object _, StackTrace stack) {
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: StateError('Protected pharmacy storage operation failed'),
        stack: stack,
        library: 'local_pharmacy',
      ),
    );
  }

  Future<void> _updateReminders() async {
    try {
      await _system?.replace(remindersEnabled, _events());
    } catch (error, stack) {
      _reportStorageError(error, stack);
    }
  }

  Future<void> replaceLibrary(Map<String, dynamic> library) =>
      _enqueue(() async {
        final candidate = PharmacyState(
          clock: _clock,
          snapshot: {
            'places': library['places'],
            'medicines': library['medicines'],
            'shopping': library['shopping'],
            'read': library['read'],
            'theme': theme.index,
            'tilt': tilt,
            'reminders': remindersEnabled,
            'libraryRevision': _libraryRevision + 1,
          },
        );
        try {
          candidate._validateLibrary();
          candidate._applyScheduledIntakes(_clock());
          await _save(candidate._snapshot());
          places
            ..clear()
            ..addAll(candidate.places);
          medicines
            ..clear()
            ..addAll(candidate.medicines);
          shopping
            ..clear()
            ..addAll(candidate.shopping);
          _read
            ..clear()
            ..addAll(candidate._read);
          _libraryRevision = candidate._libraryRevision;
          _nextMedicineId = candidate._nextMedicineId;
          _scheduleIntakeRefresh(_clock());
          if (!_disposed) notifyListeners();
          await _updateReminders();
        } finally {
          candidate.dispose();
        }
      }, reportFailure: false);

  void _validateLibrary() {
    final names = <String>{};
    for (final place in places) {
      if (place.name.trim().isEmpty || !names.add(place.name.toLowerCase())) {
        throw const FormatException('Invalid storage place');
      }
    }
    for (final medicine in medicines) {
      final plan = medicine.plan;
      if (medicine.name.trim().isEmpty ||
          !medicine.pack.isFinite ||
          medicine.pack <= 0 ||
          medicine.pack > 1000000 ||
          !medicine.remaining.isFinite ||
          medicine.remaining < 0 ||
          medicine.remaining > medicine.pack ||
          medicine.expires.isBefore(medicine.purchased) ||
          (plan != null &&
              (plan.amount < 1 ||
                  plan.amount > 10 ||
                  plan.times.isEmpty ||
                  plan.times.length > 10 ||
                  plan.times.toSet().length != plan.times.length))) {
        throw const FormatException('Invalid medicine record');
      }
    }
    if (shopping.map((item) => item.medicine).toSet().length !=
        shopping.length) {
      throw const FormatException('Invalid shopping list');
    }
  }

  Map<String, dynamic> _snapshot() => {
    ...exportLibrary(),
    'theme': theme.index,
    'tilt': tilt,
    'reminders': remindersEnabled,
    'libraryRevision': _libraryRevision,
    'nextMedicineId': _nextMedicineId,
  };

  Map<String, dynamic> exportLibrary() => {
    'places': [
      for (final place in places) {'name': place.name, 'kind': place.kind.name},
    ],
    'medicines': [
      for (final medicine in medicines)
        {
          'id': medicine._id,
          'place': places.indexOf(medicine.place),
          'name': medicine.name,
          'ingredient': medicine.ingredient,
          'category': medicine.category,
          'form': medicine.form,
          'unit': medicine.unit,
          'pack': medicine.pack,
          'remaining': medicine.remaining,
          'purchase': medicine.purchased.toIso8601String(),
          'expiry': medicine.expires.toIso8601String(),
          'last': medicine.lastActivity.toIso8601String(),
          if (medicine.intakeStart case final DateTime start)
            'intakeStart': start.toIso8601String(),
          if (medicine._intakesThrough case final DateTime through)
            'intakesThrough': through.millisecondsSinceEpoch,
          if (medicine.plan case final IntakePlan plan)
            'plan': {
              'amount': plan.amount,
              'unit': plan.unit,
              'when': plan.when,
              'times': [
                for (final time in plan.times) time.hour * 60 + time.minute,
              ],
            },
        },
    ],
    'shopping': [
      for (final item in shopping)
        {'medicine': medicines.indexOf(item.medicine), 'bought': item.bought},
    ],
    'read': _read.toList(),
  };

  void _restore(Map<String, dynamic> snapshot) {
    for (final entry in snapshot['places'] as List) {
      if (entry is String) {
        places.add(StoragePlace(entry, StorageKind.fromName(entry)));
      } else if (entry case {
        'name': final String name,
        'kind': final String kind,
      }) {
        places.add(StoragePlace(name, StorageKind.values.byName(kind)));
      } else {
        throw const FormatException('Invalid storage place');
      }
    }
    final medicineIds = <int>{};
    for (final row
        in (snapshot['medicines'] as List).cast<Map<String, dynamic>>()) {
      final plan = row['plan'] as Map<String, dynamic>?;
      final times = (plan?['times'] as List?)?.cast<int>() ?? const <int>[];
      if (times.any((time) => time < 0 || time >= 1440)) {
        throw const FormatException('Invalid schedule time');
      }
      final id = row['id'] as int? ?? medicines.length;
      if (id < 0 || !medicineIds.add(id)) {
        throw const FormatException('Invalid medicine ID');
      }
      if (id >= _nextMedicineId) _nextMedicineId = id + 1;
      final start = row['intakeStart'] as String?;
      final through = row['intakesThrough'] as int?;
      medicines.add(
        Medicine(
            place: places[row['place'] as int],
            name: row['name'] as String,
            ingredient: row['ingredient'] as String,
            category: row['category'] as String,
            form: row['form'] as String,
            unit: row['unit'] as String,
            pack: (row['pack'] as num).toDouble(),
            remaining: (row['remaining'] as num).toDouble(),
            purchased: DateTime.parse(row['purchase'] as String),
            expires: DateTime.parse(row['expiry'] as String),
            lastActivity: DateTime.parse(row['last'] as String),
            intakeStart: start == null ? null : DateTime.parse(start),
            plan: plan == null
                ? null
                : IntakePlan(
                    plan['amount'] as int,
                    plan['unit'] as String,
                    times.length,
                    plan['when'] as String,
                    [
                      for (final time in times)
                        TimeOfDay(hour: time ~/ 60, minute: time % 60),
                    ],
                  ),
          )
          .._id = id
          .._intakesThrough = through == null
              ? null
              : DateTime.fromMillisecondsSinceEpoch(through),
      );
    }
    for (final row
        in (snapshot['shopping'] as List).cast<Map<String, dynamic>>()) {
      final medicine = medicines[row['medicine'] as int];
      shopping.add(
        ShoppingItem(
          medicine.name,
          'Осталась половина упаковки или меньше',
          '1 уп.',
          medicine: medicine,
        )..bought = row['bought'] as bool,
      );
    }
    _read.addAll((snapshot['read'] as List).cast<String>());
    theme = ThemeMode.values[snapshot['theme'] as int];
    tilt = snapshot['tilt'] as bool;
    remindersEnabled = snapshot['reminders'] as bool;
    _libraryRevision = snapshot['libraryRevision'] as int? ?? 0;
    final nextId = snapshot['nextMedicineId'] as int? ?? 0;
    if (nextId > _nextMedicineId) _nextMedicineId = nextId;
  }

  @override
  void dispose() {
    pause();
    _disposed = true;
    super.dispose();
  }
}

class PharmacyScope extends InheritedNotifier<PharmacyState> {
  const PharmacyScope({
    super.key,
    required PharmacyState state,
    required super.child,
  }) : super(notifier: state);

  static PharmacyState of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PharmacyScope>()!.notifier!;

  static PharmacyState read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<PharmacyScope>()!.notifier!;
}
