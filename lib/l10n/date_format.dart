import 'package:intl/date_symbol_data_local.dart';
import 'package:intl/intl.dart';

import 'l10n.dart';

/// 只用於畫面顯示，保留機台既有的中文格式和 24 小時制。
String formatAppDateTime(DateTime date, {bool chineseHyphens = false}) {
  _ensureDateSymbols();
  final format = L10n.current == AppLanguage.zhTW
      ? DateFormat(
          chineseHyphens ? 'yyyy-MM-dd HH:mm' : 'yyyy/MM/dd HH:mm',
          'en',
        )
      : DateFormat.yMd(_dateLocale).add_Hm();
  return format.format(date);
}

String formatAppMonthDay(DateTime date) {
  _ensureDateSymbols();
  final format = L10n.current == AppLanguage.zhTW
      ? DateFormat('MM/dd', 'en')
      : DateFormat.Md(_dateLocale);
  return format.format(date);
}

bool _dateSymbolsReady = false;

/// `DateFormat` 指定語言前要先載入日期資料,否則會丟 LocaleDataException
/// (連 `DateFormat.localeExists` 都會)。內建資料是同步載入的,第一次用時載一次。
void _ensureDateSymbols() {
  if (_dateSymbolsReady) return;
  initializeDateFormatting();
  _dateSymbolsReady = true;
}

String get _dateLocale => L10n.current.code;
