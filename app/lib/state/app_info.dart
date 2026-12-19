import '../update/update_config.dart' show updateRepo;

/// Build-time app metadata.
///
/// There is no package_info plugin in the dependency set, so the version is a
/// constant kept in sync with `pubspec.yaml` (checked by tooling tests). Release builds can
/// override it with `--dart-define=DSH_APP_VERSION=1.2.0+7`.
abstract final class AppInfo {
  static const version = String.fromEnvironment('DSH_APP_VERSION', defaultValue: '2.2.2+1');

  /// "1.0.0 (1)" for display.
  static String get displayVersion {
    final parts = version.split('+');
    return parts.length == 2 ? '${parts[0]} (${parts[1]})' : version;
  }

  /// The app's name as the phone shows it: launcher, Recents, notifications, system
  /// settings, the licence page. Matches `android:label` in AndroidManifest.xml.
  static const name = 'AgentBox';

  /// The in-app wordmark: the drawer's lockup, the welcome page and the brand mark's
  /// spoken label.
  static const wordmark = 'AgentBox';

  /// Required wording: open-source origin notice shown on About and license pages.
  static String get disclaimer => 'AgentBox 为基于 dsh-Go（AGPL-3.0）深度改造的轻量多 Agent Linux 容器，与 DeepSeek 官方无关。';

  /// The line under the brand mark (welcome page, About).
  static String get slogan => 'Debian Slim · Root 直通 · 多 Agent 自由管理';

  /// AgentBox 自身发版仓库（支持应用内自动检查更新与 GitHub Actions 长期迭代）。
  static const officialRepo = updateRepo;
  static const officialRepoHost = 'github.com/$officialRepo';
  static const officialRepoUrl = 'https://github.com/$officialRepo';
  static const officialWebsiteHost = 'github.com/$officialRepo';
  static const officialWebsiteUrl = 'https://github.com/$officialRepo';

  /// 上游开源项目信息（遵循 AGPL-3.0 保留原作者归属与上游同步来源）。
  static const upstreamRepo = 'ccch1mneyyy/dsh-Go';
  static const upstreamRepoUrl = 'https://github.com/$upstreamRepo';

  /// The original DSH Go author and their personal profiles, not project pages.
  static const author = 'ccch1mneyyy';
  static const authorWebsiteHost = 'chimneys.ai';
  static const authorWebsiteUrl = 'https://chimneys.ai';
  static const authorBilibiliName = 'ccchimneyyy';
  static const authorBilibiliUrl = 'https://b23.tv/9WBns6Y';
  static const authorXHandle = '@cccch1mneyyyy';
  static const authorXUrl = 'https://x.com/cccch1mneyyyy';
  static const authorGithubUrl = 'https://github.com/ccch1mneyyy';

  static const deepseekPlatform = 'https://platform.deepseek.com/api_keys';
  static const remoteConsole = 'https://dsh.r2049.cn/app';

  /// DSH Remote's upstream, credited under the DSH Remote card as its GitHub
  /// handle and name.
  static const remoteProject = 'liguobao/ds-harness-remote';
  static const remoteProjectUrl = 'https://github.com/$remoteProject';
}
