import 'package:flutter/material.dart';

import 'app_colors.dart';

/// Figma 使用粗體襯線中文字型;機台 (Ubuntu/L4T) 上對應 Noto Serif CJK TC。
///
/// 後面是保底。Flutter 在 Linux 上只要清單裡有一個字型找得到,就只用清單裡的字型,
/// 清單沒涵蓋的字會變成方框或空白,所以每種文字都要有指名的字型:
/// * 中文:Raspberry Pi OS 預設只有 Droid Sans Fallback (它沒有英數字);
/// * 英數字與越南文:DejaVu Sans (要排在 Droid Sans Fallback 前面);
/// * 泰文:fonts-thai-tlwg 的 Loma / Garuda,或 Noto Sans Thai、FreeSerif。
const List<String> kSerifFallback = [
  'Noto Serif TC',
  'Noto Serif CJK TC',
  'Source Han Serif TC',
  'PMingLiU',
  'serif',
  'DejaVu Sans',
  'Noto Sans CJK TC',
  'WenQuanYi Zen Hei',
  'Droid Sans Fallback',
  'Noto Sans Thai',
  'Loma',
  'Garuda',
  'FreeSerif',
];

class AppTheme {
  AppTheme._();

  static ThemeData get light {
    final base = ThemeData(
      useMaterial3: true,
      colorScheme: ColorScheme.fromSeed(
        seedColor: AppColors.navy,
        primary: AppColors.navy,
        error: AppColors.error,
      ),
      scaffoldBackgroundColor: Colors.white,
      fontFamilyFallback: kSerifFallback,
    );
    return base.copyWith(
      textTheme: base.textTheme.apply(
        fontFamilyFallback: kSerifFallback,
        bodyColor: AppColors.navy,
        displayColor: AppColors.navy,
      ),
      snackBarTheme: const SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: AppColors.navy,
      ),
    );
  }
}

/// 設計稿中的主要字級。
class AppText {
  AppText._();

  static const TextStyle heavy = TextStyle(
    fontWeight: FontWeight.w900,
    fontFamilyFallback: kSerifFallback,
    height: 1.2,
  );

  static TextStyle size(double fontSize, {Color? color}) =>
      heavy.copyWith(fontSize: fontSize, color: color);
}
