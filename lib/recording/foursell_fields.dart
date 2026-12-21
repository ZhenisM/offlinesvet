import 'package:offlinesvet/customer/lead_form/lead_form_model.dart';
import 'package:offlinesvet/recording/foursell_field_specs.dart';

/// Сопоставление анкеты лида (поля Bitrix24 из формы №81) и полей анкеты
/// 4sell (fields.json, svet-demo-v1).
///
/// В 4sell значения передаются ПОДПИСЯМИ вариантов (как в fields.json),
/// а не ID списков Bitrix. Подписи у нас и у 4sell почти совпадают;
/// расхождения сводит [_norm] («25-35 лет» → «25-35», «1 (один)» → «1»).
/// Значение, которого нет в вариантах 4sell (например, психотип «Диджитал»),
/// считается НЕПРЕДСТАВИМЫМ: его не отправляем, иначе 4sell ответит 422.
///
/// Видимость повторяет логику leadFields(): скрытая ветка анкеты (например,
/// высоты по комнатам при «одинаковой» высоте) — это null, как и в лиде.

/// Название помещения в анкете → суффикс ключа 4sell.
const Map<String, String> fsRoomSuffix = {
  'Зал': 'zal',
  'Спальня': 'bedroom',
  'Кухня': 'kitchen',
  'Дом': 'house',
  'Детская': 'kids',
  'Холл': 'lobby',
  'Коридор': 'corridor',
  'Санузел': 'bathroom',
  'Улица': 'street',
  'Офис': 'office',
  'Прочее': 'other',
};

/// Поля этапа «Данные клиента» (остальные — «Выявление потребности»).
const Set<String> fsClientDataKeys = {
  'client_name',
  'client_phone',
  'client_gender',
  'age_range',
  'companions_count',
  'companions_who',
  'psychotype',
  'source',
};

/// Текстовые и числовые поля — уходят после паузы в наборе.
bool fsIsTyped(String key) {
  final t = fsFieldByKey[key]?.type;
  return t == 'text' || t == 'tel' || t == 'number';
}

/// Маркер «значение есть, но в вариантах 4sell его нет».
class FsUnrepresentable {
  const FsUnrepresentable();
}

const fsUnrepresentable = FsUnrepresentable();

/// Внешние поля анкеты (не в LeadFormData): имя и телефон.
class FsExtra {
  FsExtra({required this.name, required this.phone, this.setName, this.setPhone});
  final String name;
  final String phone;
  final void Function(String v)? setName;
  final void Function(String v)? setPhone;
}

// ---------------------------------------------------------------------
// Подписи
// ---------------------------------------------------------------------

String? _labelOf(String field, String? id) {
  if (id == null) return null;
  for (final o in lfOptions(field)) {
    if (o.id == id) return o.label;
  }
  return null;
}

final _digitsInBrackets = RegExp(r'^(\d+)\s*\(');

/// Наша подпись → вариант 4sell для [key]. null — такого варианта нет.
String? _norm(String key, String ours) {
  final opts = fsFieldByKey[key]?.options ?? const [];
  if (opts.contains(ours)) return ours;
  final t = ours.trim();
  if (opts.contains(t)) return t;
  final noYears = t.replaceAll(RegExp(r'\s*лет$'), '');
  if (opts.contains(noYears)) return noYears;
  final m = _digitsInBrackets.firstMatch(t);
  if (m != null && opts.contains(m.group(1))) return m.group(1);
  return null;
}

/// Вариант 4sell → ID варианта нашего списка [field].
String? _idFor(String key, String field, String fsLabel) {
  for (final o in lfOptions(field)) {
    if (_norm(key, o.label) == fsLabel) return o.id;
  }
  return null;
}

List<String> _ordered(String key, Iterable<String> labels) {
  final opts = fsFieldByKey[key]?.options ?? const [];
  final set = labels.toSet();
  return [for (final o in opts) if (set.contains(o)) o];
}

num? _num(String? s) => s == null ? null : num.tryParse(s.replaceAll(',', '.').trim());

String _numText(Object v) {
  final n = v is num ? v : num.tryParse(v.toString().replaceAll(',', '.'));
  if (n == null) return v.toString();
  if (n == n.roundToDouble()) return n.toInt().toString();
  return n.toString().replaceAll('.', ',');
}

// ---------------------------------------------------------------------
// Привязки полей
// ---------------------------------------------------------------------

typedef _Read = Object? Function(LeadFormData d, FsExtra x);
typedef _Write = bool Function(LeadFormData d, FsExtra x, Object? v);
typedef _Vis = bool Function(LeadFormData d);
typedef _Reveal = void Function(LeadFormData d);

class _Binding {
  const _Binding(this.key, {required this.read, required this.write, this.visible, this.reveal});
  final String key;
  final _Read read;
  final _Write write;
  final _Vis? visible;
  final _Reveal? reveal;
}

bool _always(LeadFormData d) => true;

/// radio ← одиночный список.
_Binding _radio(String key, String field, {_Vis? visible, _Reveal? reveal}) => _Binding(
      key,
      visible: visible,
      reveal: reveal,
      read: (d, x) {
        final l = _labelOf(field, d.single[field]);
        if (l == null) return null;
        return _norm(key, l) ?? fsUnrepresentable;
      },
      write: (d, x, v) {
        if (v == null) {
          d.single.remove(field);
          return true;
        }
        final id = _idFor(key, field, v.toString());
        if (id == null) return false;
        d.single[field] = id;
        return true;
      },
    );

/// checkbox (у 4sell) ← одиночный список у нас: отправляем [подпись],
/// из предложения берём первый вариант.
_Binding _checkFromSingle(String key, String field, {_Vis? visible, _Reveal? reveal}) => _Binding(
      key,
      visible: visible,
      reveal: reveal,
      read: (d, x) {
        final l = _labelOf(field, d.single[field]);
        if (l == null) return null;
        final n = _norm(key, l);
        return n == null ? fsUnrepresentable : [n];
      },
      write: (d, x, v) {
        final list = v is List ? v.map((e) => e.toString()).toList() : (v == null ? <String>[] : [v.toString()]);
        if (list.isEmpty) {
          d.single.remove(field);
          return true;
        }
        final id = _idFor(key, field, list.first);
        if (id == null) return false;
        d.single[field] = id;
        return true;
      },
    );

/// checkbox ← множественный список.
_Binding _checkFromMulti(String key, String field) => _Binding(
      key,
      read: (d, x) {
        final ids = d.multi[field];
        if (ids == null || ids.isEmpty) return null;
        final labels = <String>[];
        for (final id in ids) {
          final l = _labelOf(field, id);
          final n = l == null ? null : _norm(key, l);
          if (n != null) labels.add(n);
        }
        if (labels.isEmpty) return fsUnrepresentable;
        return _ordered(key, labels);
      },
      write: (d, x, v) {
        final list = v is List ? v.map((e) => e.toString()).toList() : (v == null ? <String>[] : [v.toString()]);
        final ids = <String>{};
        for (final l in list) {
          final id = _idFor(key, field, l);
          if (id == null) return false;
          ids.add(id);
        }
        if (ids.isEmpty) {
          d.multi.remove(field);
        } else {
          d.multi[field] = ids;
        }
        return true;
      },
    );

/// number ← текстовое поле «своё значение».
_Binding _number(String key, String field, {_Vis? visible, _Reveal? reveal}) => _Binding(
      key,
      visible: visible,
      reveal: reveal,
      read: (d, x) => _num(d.text[field]),
      write: (d, x, v) {
        if (v == null) {
          d.text.remove(field);
          return true;
        }
        final n = v is num ? v : _num(v.toString());
        if (n == null) return false;
        d.text[field] = _numText(n);
        return true;
      },
    );

/// ID варианта «Свое значение» в списке [field].
String? _customId(String field) {
  for (final o in lfOptions(field)) {
    if (o.label.toLowerCase().startsWith('свое')) return o.id;
  }
  return null;
}

bool _roomOn(LeadFormData d, String room) => d.rooms.contains(room);

void _addRoom(LeadFormData d, String room) => d.rooms.add(room);

final List<_Binding> _bindings = _buildBindings();

List<_Binding> _buildBindings() {
  final b = <_Binding>[
    _Binding(
      'client_name',
      read: (d, x) => x.name.trim().isEmpty ? null : x.name.trim(),
      write: (d, x, v) {
        if (x.setName == null) return false;
        x.setName!(v?.toString() ?? '');
        return true;
      },
    ),
    _Binding(
      'client_phone',
      read: (d, x) => x.phone.trim().isEmpty ? null : x.phone.trim(),
      write: (d, x, v) {
        if (x.setPhone == null) return false;
        x.setPhone!(v?.toString() ?? '');
        return true;
      },
    ),
    _radio('client_gender', LfF.gender),
    _radio('age_range', LfF.age),
    _radio('companions_count', LfF.peopleCount),
    _checkFromMulti('companions_who', LfF.whoWasWith),
    _Binding(
      'rooms',
      read: (d, x) => d.rooms.isEmpty ? null : _ordered('rooms', d.rooms),
      write: (d, x, v) {
        final list = v is List ? v.map((e) => e.toString()).toList() : (v == null ? <String>[] : [v.toString()]);
        if (list.any((l) => !fsRoomSuffix.containsKey(l))) return false;
        d.rooms
          ..clear()
          ..addAll(list);
        return true;
      },
    ),
    _Binding(
      'same_ceiling_height',
      read: (d, x) => d.sameHeight == null ? null : (d.sameHeight! ? 'Одинаковая' : 'Разная'),
      write: (d, x, v) {
        if (v == null) {
          d.sameHeight = null;
        } else if (v == 'Одинаковая') {
          d.sameHeight = true;
        } else if (v == 'Разная') {
          d.sameHeight = false;
        } else {
          return false;
        }
        return true;
      },
    ),
    _radio('ceiling_height_common', LfF.heightAll,
        visible: (d) => d.sameHeight == true, reveal: (d) => d.sameHeight = true),
    _number('ceiling_height_common_custom', LfF.heightAllCustom,
        visible: (d) => d.sameHeight == true && lfIsCustom(LfF.heightAll, d.single[LfF.heightAll]),
        reveal: (d) {
          d.sameHeight = true;
          final id = _customId(LfF.heightAll);
          if (id != null) d.single[LfF.heightAll] = id;
        }),
  ];

  for (final r in lfRooms) {
    final s = fsRoomSuffix[r.label];
    if (s == null) continue;
    final room = r.label;
    b.addAll([
      _radio('ceiling_height_$s', r.height,
          visible: (d) => d.sameHeight == false && _roomOn(d, room),
          reveal: (d) {
            d.sameHeight = false;
            _addRoom(d, room);
          }),
      _number('ceiling_height_${s}_custom', r.heightCustom,
          visible: (d) => d.sameHeight == false && _roomOn(d, room) && lfIsCustom(r.height, d.single[r.height]),
          reveal: (d) {
            d.sameHeight = false;
            _addRoom(d, room);
            final id = _customId(r.height);
            if (id != null) d.single[r.height] = id;
          }),
      _radio('area_m2_$s', r.area, visible: (d) => _roomOn(d, room), reveal: (d) => _addRoom(d, room)),
      _radio('light_points_$s', r.points,
          visible: (d) => d.extraLight && _roomOn(d, room),
          reveal: (d) {
            d.single[LfF.extraLight] = lfExtraLightYes;
            _addRoom(d, room);
          }),
      _number('light_points_${s}_custom', r.pointsCustom,
          visible: (d) => d.extraLight && _roomOn(d, room) && lfIsCustom(r.points, d.single[r.points]),
          reveal: (d) {
            d.single[LfF.extraLight] = lfExtraLightYes;
            _addRoom(d, room);
            final id = _customId(r.points);
            if (id != null) d.single[r.points] = id;
          }),
      _checkFromSingle('style_room_$s', r.style,
          visible: (d) => d.separateStyle == true && _roomOn(d, room),
          reveal: (d) {
            d.separateStyle = true;
            _addRoom(d, room);
          }),
    ]);
  }

  b.addAll([
    _radio('has_extra_light', LfF.extraLight),
    _Binding(
      'style_mode',
      read: (d, x) => d.separateStyle == null ? null : (d.separateStyle! ? 'Раздельный' : 'Общий'),
      write: (d, x, v) {
        if (v == null) {
          d.separateStyle = null;
        } else if (v == 'Раздельный') {
          d.separateStyle = true;
        } else if (v == 'Общий') {
          d.separateStyle = false;
        } else {
          return false;
        }
        return true;
      },
    ),
    _checkFromSingle('common_styles', LfF.styleAll,
        visible: (d) => d.separateStyle == false, reveal: (d) => d.separateStyle = false),
    _checkFromSingle('source', LfF.source),
    _radio('repair_stage', LfF.repairStage),
    _radio('psychotype', LfF.psychotype),
    _checkFromSingle('goods', LfF.category),
  ]);

  // Каждое поле 4sell должно быть привязано ровно один раз.
  assert(() {
    final keys = b.map((e) => e.key).toList();
    final missing = fsFieldSpecs.map((f) => f.key).where((k) => !keys.contains(k)).toList();
    final unknown = keys.where((k) => !fsFieldByKey.containsKey(k)).toList();
    return missing.isEmpty && unknown.isEmpty && keys.toSet().length == keys.length;
  }(), 'foursell_fields: привязки не совпадают с fields.json');
  return b;
}

final Map<String, _Binding> _byKey = {for (final x in _bindings) x.key: x};

// ---------------------------------------------------------------------
// Публичное API
// ---------------------------------------------------------------------

/// Текущие значения анкеты в ключах 4sell. В карте есть все 83 ключа:
/// значение по fields.json, null (пусто / скрыто) или [fsUnrepresentable].
Map<String, Object?> fsSnapshot(LeadFormData d, FsExtra x) {
  final out = <String, Object?>{};
  for (final bnd in _bindings) {
    final vis = (bnd.visible ?? _always)(d);
    out[bnd.key] = vis ? bnd.read(d, x) : null;
  }
  return out;
}

/// Видно ли поле в анкете сейчас (иначе автозаполнение его не трогает).
bool fsIsVisible(LeadFormData d, String key) => (_byKey[key]?.visible ?? _always)(d);

/// Записать значение 4sell в анкету. [reveal] — сделать поле видимым
/// (выбрать помещение, ветку высоты/стиля) — только по решению менеджера.
/// false — значение не подходит к нашей анкете.
bool fsApply(LeadFormData d, FsExtra x, String key, Object? value, {bool reveal = false}) {
  final bnd = _byKey[key];
  if (bnd == null) return false;
  if (!fsValueValid(key, value)) return false;
  if (reveal && value != null) bnd.reveal?.call(d);
  final ok = bnd.write(d, x, value);
  if (ok) d.markExternalChange();
  return ok;
}

/// Значение соответствует типу и вариантам поля по fields.json.
bool fsValueValid(String key, Object? value) {
  final spec = fsFieldByKey[key];
  if (spec == null) return false;
  if (value == null) return true;
  switch (spec.type) {
    case 'radio':
      return value is String && spec.options.contains(value);
    case 'checkbox':
      return value is List && value.every((e) => e is String && spec.options.contains(e));
    case 'number':
      return value is num || (value is String && _num(value) != null);
    default:
      return value is String;
  }
}

/// Значение для показа менеджеру.
String fsDisplay(Object? v) {
  if (v == null) return '—';
  if (v is List) return v.isEmpty ? '—' : v.join(', ');
  if (v is num) return _numText(v);
  return v.toString();
}

/// Канонический вид для сравнения значений.
String fsCanon(Object? v) {
  if (v == null) return '';
  if (v is List) return v.map((e) => e.toString()).join('\u0001');
  if (v is num) return _numText(v);
  return v.toString();
}
