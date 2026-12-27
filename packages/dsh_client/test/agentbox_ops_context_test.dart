import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  test('AgentBoxOpsApi passes query parameters cleanly without percent-encoding ?', () async {
    String? seenPath;
    String? seenBackend;
    String? seenCheckLatest;
    String? seenCwd;
    String? seenQuery;
    Map<String, Object?>? postedBody;

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    server.listen((req) async {
      seenPath = req.uri.path;
      if (req.uri.path == '/dsh-go/v1/ecosystem/workspace-files' && req.method == 'GET') {
        seenCwd = req.uri.queryParameters['cwd'];
        seenQuery = req.uri.queryParameters['q'];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'files': [
              {'path': 'lib/main.dart', 'kind': 'file'},
              {'path': 'lib/ui', 'kind': 'directory'},
            ],
          }));
      } else if (req.uri.path == '/dsh-go/v1/ecosystem/context-config' && req.method == 'GET') {
        seenBackend = req.uri.queryParameters['backend'];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'backendId': seenBackend,
            'mode': 'live-acp',
            'supportsLiveSwitch': true,
            'defaultContextWindow': '1000000',
            'presets': [
              {'id': '400000', 'label': '400K'},
              {'id': '512000', 'label': '512K'},
              {'id': '1000000', 'label': '1M'},
            ],
          }));
      } else if (req.uri.path == '/dsh-go/v1/ecosystem/context-config' && req.method == 'POST') {
        final raw = await utf8.decoder.bind(req).join();
        postedBody = (jsonDecode(raw) as Map).cast<String, Object?>();
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'ok': true,
            'restarted': 1,
            'config': {
              'backendId': postedBody?['backend'],
              'mode': 'dsh-models',
              'models': [
                {
                  'provider': 'deepseek-official',
                  'providerName': 'DeepSeek 官方',
                  'id': 'deepseek-flash',
                  'fullId': 'deepseek-official/deepseek-flash',
                  'name': 'DeepSeek-V4.1-Flash',
                  'contextWindow': 512000,
                  'input': ['text', 'image'],
                  'source': 'builtin',
                },
              ],
              'dsh': {
                'auto': true,
                'thresholdRatio': 0.72,
                'custom': true,
                'defaultProvider': 'deepseek-official',
                'defaultModel': 'deepseek-flash',
                'brokenDefault': false,
                'piImportableCount': 5,
              },
            },
          }));
      } else if (req.uri.path == '/dsh-go/v1/ecosystem/cli/status' && req.method == 'GET') {
        seenCheckLatest = req.uri.queryParameters['checkLatest'];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'agyAutoUpdateDisabled': false,
            'agyRollbackAvailable': false,
            'clis': const <Object?>[],
          }));
      } else if (req.uri.path == '/dsh-go/v1/ecosystem/agy-quota' && req.method == 'GET') {
        seenCheckLatest = req.uri.queryParameters['refresh'];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'ok': true,
            'status': 'ok',
            'fetchedAt': 1797785000000,
            'cached': false,
            'description': 'Models share weekly and 5h limits.',
            'groups': [
              {
                'name': 'Gemini Models',
                'description': 'Gemini Neon, Gemini Carbon',
                'buckets': [
                  {
                    'id': 'gemini-5h',
                    'name': 'Five Hour Limit Remaining',
                    'window': '5h',
                    'remainingFraction': 0.56,
                    'resetTime': '2026-12-20T20:47:11Z',
                  },
                  {
                    'id': 'gemini-weekly',
                    'name': 'Weekly Limit Remaining',
                    'window': 'weekly',
                    'remainingFraction': 0.69,
                    'resetTime': '2026-12-27T03:05:00Z',
                  },
                ],
              },
            ],
          }));
      } else if (req.uri.path == '/dsh-go/v1/ecosystem/agent-quota') {
        seenBackend = req.uri.queryParameters['agent'];
        seenCheckLatest = req.uri.queryParameters['refresh'];
        req.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'ok': true,
            'agent': seenBackend ?? 'acp:mcode',
            'source': 'minimax coding_plan/remains',
            'status': 'ok',
            'fetchedAt': 1797785000000,
            'cached': false,
            'groups': [
              {
                'name': 'MiniMax Token Plan',
                'description': 'MiniMax Coding / Token Plan 通用模型额度',
                'buckets': [
                  {
                    'id': 'mcode-5h',
                    'name': 'Five Hour Limit Remaining',
                    'window': '5h',
                    'remainingFraction': 0.85,
                    'unlimited': false,
                    'resetTime': '2026-12-20T21:00:00Z',
                    'remainsMs': 10380000,
                  },
                  {
                    'id': 'mcode-weekly',
                    'name': 'Weekly Limit Remaining',
                    'window': 'weekly',
                    'remainingFraction': 1.0,
                    'unlimited': true,
                    'resetTime': '2026-12-27T16:00:00Z',
                    'remainsMs': 597600000,
                  },
                ],
              },
            ],
          }));
      } else {
        req.response
          ..statusCode = 404
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'error': {'code': 'not-found', 'message': 'unexpected path: ${req.uri}'},
          }));
      }
      await req.response.close();
    });

    final conn = DshConnection(Uri.parse('http://127.0.0.1:${server.port}'));
    addTearDown(conn.close);
    final client = DshClient(conn);

    final files = await client.agentWorkspaceFiles('/work/my app', 'chat main');
    expect(seenPath, '/dsh-go/v1/ecosystem/workspace-files');
    expect(seenCwd, '/work/my app');
    expect(seenQuery, 'chat main');
    expect(files.map((f) => f.path).toList(), ['lib/main.dart', 'lib/ui']);

    final cfg = await client.getAgentContextConfig('acp:mcode');
    expect(seenPath, '/dsh-go/v1/ecosystem/context-config');
    expect(seenBackend, 'acp:mcode');
    expect(cfg.backendId, 'acp:mcode');
    expect(cfg.mode, 'live-acp');
    expect(cfg.defaultContextWindow, '1000000');

    final updated = await client.updateAgentContextConfig(
      'acp:dsh',
      {'provider': 'deepseek-official', 'modelId': 'deepseek-flash', 'contextWindow': 512000},
      restartSessions: true,
    );
    expect(updated.restarted, 1);
    expect(updated.config.mode, 'dsh-models');
    expect(updated.config.piModels.length, 1);
    expect(updated.config.piModels.first.input, ['text', 'image']);
    expect(updated.config.dsh?.piImportableCount, 5);
    expect(postedBody?['backend'], 'acp:dsh');
    expect(postedBody?['restartSessions'], isTrue);

    final caps = AgentSessionCapabilities.fromJson({
      'images': {
        'mediaTypes': ['image/png'],
        'maxImageBytes': 5242880,
        'maxMessageImageBytes': 10485760,
        'maxImagesPerMessage': 8,
        'maxImageDimension': 8000,
        'maxImagePixels': 64000000,
      },
      'modalities': {'image': true, 'audio': true, 'embeddedContext': true},
    });
    expect(caps.images, isTrue);
    expect(caps.supportsAudio, isTrue);
    expect(caps.supportsEmbeddedContext, isTrue);

    await client.cliCenterStatus(checkLatest: true);
    expect(seenPath, '/dsh-go/v1/ecosystem/cli/status');
    expect(seenCheckLatest, '1');

    final quota = await client.getAgyQuota(refresh: true);
    expect(seenPath, '/dsh-go/v1/ecosystem/agy-quota');
    expect(seenCheckLatest, '1');
    expect(quota.ok, isTrue);
    expect(quota.hasBuckets, isTrue);
    expect(quota.groups.single.name, 'Gemini Models');
    expect(quota.groups.single.buckets.first.remainingFraction, closeTo(0.56, 0.001));
    expect(quota.groups.single.buckets.first.resetTime, isNotNull);

    final mmQuota = await client.getAgentQuota('acp:mcode', refresh: true);
    expect(seenPath, '/dsh-go/v1/ecosystem/agent-quota');
    expect(seenBackend, 'acp:mcode');
    expect(seenCheckLatest, '1');
    expect(mmQuota.ok, isTrue);
    expect(mmQuota.agent, 'acp:mcode');
    expect(mmQuota.groups.single.buckets[0].remainingFraction, closeTo(0.85, 0.001));
    expect(mmQuota.groups.single.buckets[0].remainsMs, 10380000);
    expect(mmQuota.groups.single.buckets[1].unlimited, isTrue);
  });
}
