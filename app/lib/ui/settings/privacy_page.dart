// 隐私与分享: 配置分享、OCR 披露与凭证管理（已彻底移除上游匿名遥测与 DeepSeek 日志上传）。

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../desktop/platform.dart';
import '../../l10n/l10n.dart';
import '../../state/credential_recovery.dart';
import '../phone/phone_control_screen.dart';
import '../share_code/profile_share_sheet.dart';
import '../share_hosted/hosted_links_tile.dart';
import '../shell/page_frame.dart';
import 'credential_recovery_dialog.dart';
import 'settings_widgets.dart';

class PrivacyPage extends ConsumerWidget {
  const PrivacyPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = context.l10n;
    return AppPage.list(
      title: l10n.hubPrivacy,
      children: [
        SettingsSection(
          title: l10n.hubPrivacySharing,
          children: [
            const HostedLinksSettingsTile(icon: false),
            SettingsTile(spot: Spots.shareConfig, onTap: () => unawaited(showShareProfileSheet(context))),
          ],
        ),
        if (ref.watch(credentialsUnreadableProvider).value ?? false)
          SettingsSection(
            title: l10n.harmonyCredentialsSection,
            children: [
              SettingsTile(
                title: l10n.harmonyCredentialsClear,
                subtitle: l10n.harmonyCredentialsUnreadable,
                danger: true,
                onTap: () => unawaited(confirmCredentialRecovery(context, ref)),
              ),
            ],
          ),
        SettingsSection(
          title: '本地隐私保护',
          footer: const Text('AgentBox 已彻底关闭上游匿名统计与自动更新上报，所有容器文件、Agent 配置、Skills 与 MCP 设置均仅保存在本机。'),
          children: const [
            SettingsTile(
              title: '上游遥测与匿名统计',
              subtitle: '已永久禁用',
              value: Text('已关闭'),
            ),
          ],
        ),
        if (!isDesktop)
          SettingsSection(
            title: l10n.phoneLocalOcrTitle,
            footer: Text('${l10n.phoneLocalOcrDisclosure}\n\n${l10n.phoneLocalOcrDetails}'),
            children: [
              ListTile(
                title: Text(l10n.phoneLocalOcrTitle),
                onTap: () => unawaited(
                  Navigator.of(context).push<void>(MaterialPageRoute<void>(builder: (_) => const PhoneControlScreen())),
                ),
              ),
            ],
          ),
      ],
    );
  }
}
