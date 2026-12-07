import 'package:flutter/widgets.dart';

import '../../l10n/l10n.dart';

/// Fits translated labels in fixed design slots while preserving the source layout.
Widget fitTranslatedText(
  Text text, {
  Alignment alignment = Alignment.centerLeft,
}) => L10n.current == AppLanguage.zhTW
    ? text
    : FittedBox(fit: BoxFit.scaleDown, alignment: alignment, child: text);
