import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:offlinesvet/cart/cart_local_store.dart';

/// Сброс текущего клиента при входе в приложение.
///
/// Менеджер начинает работу «с чистого листа»: текущий клиент не выбран,
/// поэтому запись разговора, начатая кнопкой «Записать разговор», ни к кому
/// не привязана, пока менеджер сам не выберет клиента:
///  - выбрал корзину клиента (в корзине или поиском) → запись к этому клиенту;
///  - открыл «Анкету лида» / «Некачественный лид» → запись к новому лиду.
///
/// Текущая корзина — общий для менеджера флаг на сервере (мультикорзина,
/// тот же, что на offline.svet.kz), поэтому снимаем его и там
/// (cart_save.php, action=clear_current). Без интернета снимаем только
/// локально; сервер снимется при следующем входе с сетью.
class CurrentClientReset {
  CurrentClientReset._();

  /// [userId] — user_id менеджера; если не передан, берётся из настроек.
  static Future<void> run({String? userId}) async {
    final prefs = await SharedPreferences.getInstance();
    final uid = userId ?? prefs.getString('user_id');
    if (uid == null || uid.isEmpty) return;

    // 1. Локально: активный клиент и активная корзина (ключи CustomerStorage).
    await prefs.remove('active_customer_id_$uid');
    await prefs.remove('active_cart_id_$uid');

    // 2. Локальная копия корзин: ни одна не текущая (значок корзины = 0).
    try {
      await CartLocalStore.setCurrent('');
    } catch (e) {
      debugPrint('CurrentClientReset: локальные корзины: $e');
    }

    // 3. Сервер: снять IS_CURRENT со всех корзин менеджера.
    try {
      await Dio().post(
        'https://prons.kz/ajax/offlinesvet/cart_save.php',
        data: {'action': 'clear_current', 'manager_id': uid},
        options: Options(
          contentType: Headers.formUrlEncodedContentType,
          sendTimeout: const Duration(seconds: 5),
          receiveTimeout: const Duration(seconds: 5),
        ),
      );
    } catch (e) {
      debugPrint('CurrentClientReset: сервер недоступен, снято только локально ($e)');
    }
  }
}
