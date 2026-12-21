import 'package:flutter_test/flutter_test.dart';
import 'package:offlinesvet/customer/lead_form/lead_form_model.dart';
import 'package:offlinesvet/recording/foursell_field_specs.dart';
import 'package:offlinesvet/recording/foursell_fields.dart';

void main() {
  test('все 83 поля привязаны, пустая анкета = все null', () {
    final d = LeadFormData();
    final snap = fsSnapshot(d, FsExtra(name: '', phone: ''));
    expect(snap.length, 83);
    expect(fsFieldSpecs.length, 83);
    expect(snap.values.every((v) => v == null), true);
  });

  test('снимок: подписи нормализуются, скрытые ветки = null, значения валидны', () {
    final d = LeadFormData();
    String id(String f, String label) => lfOptions(f).firstWhere((o) => o.label == label).id;
    d.single[LfF.gender] = id(LfF.gender, 'Женщина');
    d.single[LfF.age] = id(LfF.age, '35-45 лет');
    d.single[LfF.peopleCount] = id(LfF.peopleCount, '2 (два)');
    d.single[LfF.psychotype] = id(LfF.psychotype, 'Диджитал');
    d.rooms.addAll(['Кухня', 'Зал']);
    d.sameHeight = false;
    final kitchen = lfRooms.firstWhere((r) => r.label == 'Кухня');
    d.single[kitchen.height] = id(kitchen.height, 'Свое значение');
    d.text[kitchen.heightCustom] = '2,95';
    d.single[LfF.heightAll] = id(LfF.heightAll, '2,7'); // скрыто: высота разная
    d.separateStyle = false;
    d.single[LfF.styleAll] = id(LfF.styleAll, 'ЛОФТ');
    d.multi[LfF.whoWasWith] = {id(LfF.whoWasWith, 'Ребенок'), id(LfF.whoWasWith, 'Мужчина')};
    final s = fsSnapshot(d, FsExtra(name: ' Анна ', phone: '+7 777'));
    expect(s['client_name'], 'Анна');
    expect(s['client_gender'], 'Женщина');
    expect(s['age_range'], '35-45');
    expect(s['companions_count'], '2');
    expect(s['psychotype'], isA<FsUnrepresentable>());
    expect(s['rooms'], ['Зал', 'Кухня']);
    expect(s['same_ceiling_height'], 'Разная');
    expect(s['ceiling_height_kitchen'], 'Свое значение');
    expect(s['ceiling_height_kitchen_custom'], 2.95);
    expect(s['ceiling_height_common'], null);
    expect(s['common_styles'], ['ЛОФТ']);
    expect(s['companions_who'], ['Мужчина', 'Ребенок']);
    for (final e in s.entries) {
      if (e.value is FsUnrepresentable) continue;
      expect(fsValueValid(e.key, e.value), true, reason: e.key);
    }
  });

  test('применение значений 4sell и reveal', () {
    final d = LeadFormData();
    var name = '';
    final x = FsExtra(name: '', phone: '', setName: (v) => name = v);
    expect(fsApply(d, x, 'age_range', '45-55'), true);
    expect(lfOptions(LfF.age).firstWhere((o) => o.id == d.single[LfF.age]).label, '45-55 лет');
    expect(fsApply(d, x, 'companions_count', '3'), true);
    expect(fsApply(d, x, 'psychotype', 'Смешанный'), false); // у нас такого нет
    expect(fsApply(d, x, 'client_name', 'Иван'), true);
    expect(name, 'Иван');
    expect(fsIsVisible(d, 'area_m2_kitchen'), false);
    expect(fsApply(d, x, 'area_m2_kitchen', '15 кв.м.', reveal: true), true);
    expect(d.rooms.contains('Кухня'), true);
    expect(fsIsVisible(d, 'area_m2_kitchen'), true);
    expect(fsApply(d, x, 'light_points_zal_custom', 12, reveal: true), true);
    expect(d.extraLight, true);
    expect(d.text[lfRooms.first.pointsCustom], '12');
    expect(fsApply(d, x, 'goods', ['Люстры', 'Споты']), true);
    final s = fsSnapshot(d, x);
    expect(s['goods'], ['Люстры']);
    expect(s['light_points_zal'], 'Свое значение');
    expect(fsApply(d, x, 'rooms', ['Кухня', 'Луна']), false);
    expect(d.externalRev > 0, true);
  });
}
