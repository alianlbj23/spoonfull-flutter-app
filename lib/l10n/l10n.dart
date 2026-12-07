import 'package:flutter/widgets.dart';

import 'translations.g.dart';

/// App 支援的介面語言。繁體中文是原文 (程式裡寫的字串),其他語言查翻譯表。
enum AppLanguage {
  zhTW('zh-TW', Locale('zh', 'TW'), '繁體中文'),
  en('en', Locale('en'), 'English'),
  id('id', Locale('id'), 'Bahasa Indonesia'),
  fil('fil', Locale('fil'), 'Filipino'),
  vi('vi', Locale('vi'), 'Tiếng Việt'),
  th('th', Locale('th'), 'ภาษาไทย');

  const AppLanguage(this.code, this.locale, this.nativeName);

  /// 存在偏好設定裡的代碼,也是 `l10n/<code>.json` 的檔名。
  final String code;
  final Locale locale;

  /// 用該語言自己寫的名稱 (語言選單永遠顯示這個,看不懂目前語言的人也找得到)。
  final String nativeName;

  static AppLanguage parse(String? code) => AppLanguage.values.firstWhere(
    (l) => l.code == code,
    orElse: () => AppLanguage.zhTW,
  );
}

/// 介面語言與翻譯查表。
///
/// 用法:`tr('拍照')`、`tr('標記 {seen}/4', {'seen': n})`。第一個參數一定是**單一個字串常值**
/// (繁體中文原文,同時是翻譯表的鍵;`tools/l10n.py` 靠它抽出所有要翻的句子),
/// 變動的部分用 `{名稱}` 佔位,不要用 `$` 內插。沒有翻譯時顯示中文原文。
class L10n {
  L10n._();

  /// 目前的介面語言。改它會讓整個 App 重畫 (見 `app.dart` 的 `LanguageScope`)。
  static final ValueNotifier<AppLanguage> language = ValueNotifier(
    AppLanguage.zhTW,
  );

  static AppLanguage get current => language.value;

  static final _placeholder = RegExp(r'\{(\w+)\}');

  static String translate(String zh, [Map<String, Object?>? args]) {
    final text = translations[current.code]?[zh] ?? zh;
    if (args == null || args.isEmpty) return text;
    return text.replaceAllMapped(_placeholder, (m) {
      final name = m[1]!;
      return args.containsKey(name) ? '${args[name]}' : m[0]!;
    });
  }
}

/// 把繁體中文原文換成目前語言的文字。見 [L10n]。
String tr(String zh, [Map<String, Object?>? args]) => L10n.translate(zh, args);
