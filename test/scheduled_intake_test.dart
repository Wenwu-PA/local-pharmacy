import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_pharmacy/frontend/shared/pharmacy_state.dart';

const morning = TimeOfDay(hour: 8, minute: 0);
const evening = TimeOfDay(hour: 20, minute: 0);

IntakePlan plan({String unit = 'шт'}) =>
    IntakePlan(2, unit, 2, 'Утром и вечером', const [morning, evening]);

Medicine medicine(StoragePlace place, {DateTime? start, double stock = 12}) =>
    Medicine(
      place: place,
      name: 'Тестовый препарат',
      ingredient: '',
      category: 'Другое',
      form: '',
      unit: 'шт',
      pack: 12,
      remaining: stock,
      purchased: DateTime(2026, 11, 20),
      expires: DateTime(2026, 12, 10),
      intakeStart: start,
      lastActivity: DateTime(2026, 11, 20),
    );

Map<String, dynamic> snapshot(PharmacyState state) => {
  ...state.exportLibrary(),
  'theme': state.theme.index,
  'tilt': state.tilt,
  'reminders': state.remindersEnabled,
};

void main() {
  test(
    'Explicit start counts elapsed doses once, including after a restart',
    () {
      var now = DateTime(2026, 11, 30, 8);
      final state = PharmacyState(clock: () => now);
      addTearDown(state.dispose);
      final home = StoragePlace('Дом', StorageKind.home);
      state.addPlace(home);
      final item = medicine(home, start: DateTime(2026, 11, 29));
      state.saveMedicine(item, plan());

      expect(item.remaining, 6);
      expect(state.shopping.single.medicine, item);
      final reopened = PharmacyState(
        snapshot: snapshot(state),
        clock: () => now,
      );
      addTearDown(reopened.dispose);
      reopened.refresh();
      reopened.pause();
      expect(reopened.medicines.single.remaining, 6);

      now = DateTime(2026, 12, 1, 8);
      reopened.refresh();
      reopened.pause();
      expect(reopened.medicines.single.remaining, 2);
      now = DateTime(2026, 12, 3, 8);
      reopened.refresh();
      reopened.pause();
      expect(reopened.medicines.single.remaining, 0);
      expect(reopened.shopping, hasLength(1));
    },
  );

  test('Legacy stock survives the upgrade, then future doses are deducted', () {
    var now = DateTime(2026, 11, 30, 12);
    final previous = PharmacyState(clock: () => now)..setTheme(ThemeMode.dark);
    addTearDown(previous.dispose);
    final home = StoragePlace('Дом', StorageKind.home);
    previous.addPlace(home);
    previous.saveMedicine(medicine(home, stock: 9), plan());
    final stored = snapshot(previous);
    final row = (stored['medicines'] as List).single as Map<String, dynamic>;
    row.remove('id');
    row.remove('intakeStart');
    row.remove('intakesThrough');

    final upgraded = PharmacyState(snapshot: stored, clock: () => now);
    addTearDown(upgraded.dispose);
    upgraded.refresh();
    upgraded.pause();
    final item = upgraded.medicines.single;
    expect(item.remaining, 9);
    expect(item.intakeStart, DateTime(2026, 11, 30));
    expect(upgraded.places.single.name, 'Дом');
    expect(upgraded.theme, ThemeMode.dark);

    now = DateTime(2026, 11, 30, 20);
    upgraded.refresh();
    upgraded.pause();
    expect(item.remaining, 7);
  });

  test('Future starts, plan changes and different units preserve stock', () {
    var now = DateTime(2026, 11, 30, 23);
    final state = PharmacyState(clock: () => now);
    addTearDown(state.dispose);
    final home = StoragePlace('Дом', StorageKind.home);
    state.addPlace(home);
    final item = medicine(home, start: DateTime(2026, 12, 1));
    state.saveMedicine(item, plan());
    expect(item.remaining, 12);

    now = DateTime(2026, 12, 1, 8);
    state.refresh();
    state.pause();
    expect(item.remaining, 10);
    state.saveMedicine(item, plan(unit: 'мг'));

    now = DateTime(2026, 12, 1, 21);
    state.refresh();
    state.pause();
    expect(item.remaining, 10);
    state.saveMedicine(item, plan());
    expect(item.remaining, 10);

    now = DateTime(2026, 12, 2, 8);
    state.refresh();
    state.pause();
    expect(item.remaining, 8);
  });

  testWidgets('Open app reconciles a dose when its time arrives', (
    tester,
  ) async {
    final testerClockStart = DateTime(2026, 11, 30, 7, 59, 59);
    var now = testerClockStart;
    final state = PharmacyState(clock: () => now);
    addTearDown(state.dispose);
    final home = StoragePlace('Дом', StorageKind.home);
    state.addPlace(home);
    final item = medicine(home, start: DateTime(2026, 11, 30));
    state.saveMedicine(item, plan());
    state.refresh();
    now = testerClockStart.add(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    state.pause();
    expect(item.remaining, 10);
  });

  test('Removing a place only removes its medicines and shopping entries', () {
    final now = DateTime(2026, 11, 30, 12);
    final state = PharmacyState(clock: () => now);
    addTearDown(state.dispose);
    final home = StoragePlace('Дом', StorageKind.home);
    final car = StoragePlace('Машина', StorageKind.car);
    state.addPlace(home);
    state.addPlace(car);
    state.saveMedicine(medicine(home, stock: 5), plan());
    final kept = medicine(car, stock: 4);
    state.saveMedicine(kept, plan());
    state.toggleBought(state.shopping.last);
    final keptId = (state.exportLibrary()['medicines'] as List).last['id'];

    state.removePlace(home);

    expect(state.places, [car]);
    expect(state.medicines, [kept]);
    expect(state.shopping.single.bought, isTrue);
    final reopened = PharmacyState(snapshot: snapshot(state), clock: () => now);
    addTearDown(reopened.dispose);
    expect(reopened.medicines.single.remaining, 4);
    expect(
      (reopened.exportLibrary()['medicines'] as List).single['id'],
      keptId,
    );
  });
}
