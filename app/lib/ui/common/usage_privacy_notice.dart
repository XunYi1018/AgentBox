import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import 'app_sheet.dart';
import 'sheet_title_bar.dart';

Future<void> showUsagePrivacyNotice(BuildContext context, {required String platform}) => showAppSheet<void>(
  context,
  heightFactor: 0.76,
  builder: (context) {
    final l10n = context.l10n;
    final theme = Theme.of(context);
    return Column(
      key: const ValueKey('usage-privacy-notice'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SheetTitleBar(l10n.shellUsagePrivacyNotice, maxLines: null),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(kSheetGutter, 4, kSheetGutter, 24),
            children: [
              for (final (title, body) in const [
                ('开源许可与定位', 'AgentBox 是基于 dsh-Go（AGPL-3.0）深度改造的轻量多 Agent Linux 容器，不与 DeepSeek Harness 绑定；你安装和使用的各 Agent 与云端模型各自适用其服务条款。'),
                ('风险提示与权限说明', '容器内 Agent 可执行命令、读写文件或（在开启 Root / 宿主机直通后）调用 Android 宿主命令。请在运行高风险操作前仔细核对，仅授予必要权限。'),
                ('隐私与数据边界', 'AgentBox 已关闭上游遥测与匿名统计上报，不会向第三方回传你的本地容器、对话或配置；云端模型与远端 MCP 请求将按你配置的端点直连。'),
              ]) ...[
                Text(title, style: theme.textTheme.titleMedium),
                const SizedBox(height: 6),
                Text(body, style: theme.textTheme.bodyMedium),
                const SizedBox(height: 16),
              ],
            ],
          ),
        ),
      ],
    );
  },
);
