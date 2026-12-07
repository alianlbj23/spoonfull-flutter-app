import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../core/theme/app_colors.dart';
import '../../core/theme/app_theme.dart';
import '../../l10n/l10n.dart';
import '../../services/app_services.dart';

/// 選介面語言。選了立刻套用並存起來 (下次開機沿用)。
///
/// 每個選項都用該語言自己的名稱顯示,標題同時放目前語言與英文,
/// 看不懂目前語言的人也能找到自己的語言。
Future<void> showLanguageDialog(BuildContext context) =>
    showDialog<void>(context: context, builder: (_) => const LanguageDialog());

class LanguageDialog extends StatelessWidget {
  const LanguageDialog({super.key});

  Future<void> _choose(BuildContext context, AppLanguage language) async {
    final storage = context.read<AppServices>().storage;
    L10n.language.value = language;
    await storage.saveLanguage(language);
    if (context.mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final title = tr('語言');
    return Dialog(
      backgroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: SizedBox(
        width: 560,
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    title == 'Language' ? title : '$title / Language',
                    key: const Key('language-title'),
                    maxLines: 1,
                    style: AppText.size(32, color: AppColors.navy),
                  ),
                ),
                const SizedBox(height: 16),
                for (final language in AppLanguage.values)
                  _LanguageOption(
                    language: language,
                    selected: language == L10n.current,
                    onTap: () => _choose(context, language),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LanguageOption extends StatelessWidget {
  const _LanguageOption({
    required this.language,
    required this.selected,
    required this.onTap,
  });

  final AppLanguage language;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(12);
    final fg = selected ? Colors.white : AppColors.navy;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Material(
        color: selected ? AppColors.navy : Colors.transparent,
        borderRadius: radius,
        child: InkWell(
          key: Key('language-${language.code}'),
          borderRadius: radius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    language.nativeName,
                    style: AppText.size(28, color: fg),
                  ),
                ),
                if (selected) Icon(Icons.check_rounded, color: fg, size: 32),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
