import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:novel_analyzer/models/api_config.dart';
import 'package:novel_analyzer/services/api_service.dart';
import 'package:novel_analyzer/state/app_state.dart';
import 'package:novel_analyzer/utils/task_scope.dart';

/// v1732：多页面并发改造行为锁定
/// TA裁决：去掉全局唯一任务限制，允许多页面同时跑任务（唯一限制=不能切书目）；
/// 终端默认只显示本页交互信息。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized(); // AppState单例构造会拉起TTS插件通道

  group('TaskScope zone', () {
    test('zone值跨await保持，未打标=system', () async {
      expect(TaskScope.current, TaskScope.system);
      final r = await TaskScope.run('scene', () async {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        expect(TaskScope.current, 'scene');
        return TaskScope.run('chat', () => TaskScope.current);
      });
      expect(r, 'chat');
      expect(TaskScope.current, TaskScope.system);
    });
  });

  group('终端按页过滤', () {
    testWidgets('本页日志+系统日志可见，其他页不可见；全部开关看全', (tester) async {
      final st = AppState.instance;
      TaskScope.run('scene', () => st.apiLog('场景页日志'));
      TaskScope.run('adapt', () => st.apiLog('改编页日志'));
      st.apiLog('系统日志');
      expect(st.apiLogs.length, st.apiLogScopes.length, reason: '来源标签与日志等长');

      final sceneView = st.visibleLogs('scene', showAll: false);
      expect(sceneView.any((l) => l.contains('场景页日志')), isTrue);
      expect(sceneView.any((l) => l.contains('系统日志')), isTrue, reason: '系统类全局可见');
      expect(sceneView.any((l) => l.contains('改编页日志')), isFalse);

      final all = st.visibleLogs('scene', showAll: true);
      expect(all.any((l) => l.contains('改编页日志')), isTrue);

      final wide = st.visibleLogs(TaskScope.system, showAll: false);
      expect(wide.any((l) => l.contains('改编页日志')), isTrue, reason: '宽屏并排=看全部');
    });
  });

  group('终止按页隔离', () {
    test('终止A页不影响B页；userAborted只标记本来源', () async {
      final api = ApiService();
      final st = AppState.instance;
      String? notified;
      api.onUserAbort = (s) {
        notified = s;
        TaskScope.run(s, () => st.userAborted = true);
      };
      TaskScope.run('scene', () {
        api.clearAbort();
        expect(api.isAborted, isFalse);
      });
      api.abortScope('scene');
      expect(notified, 'scene');
      expect(TaskScope.run('scene', () => api.isAborted), isTrue);
      expect(TaskScope.run('adapt', () => api.isAborted), isFalse, reason: '其他页不受影响');
      expect(TaskScope.run('scene', () => st.userAborted), isTrue);
      expect(TaskScope.run('adapt', () => st.userAborted), isFalse);
      TaskScope.run('scene', () => st.userAborted = false);
      expect(TaskScope.run('scene', () => st.userAborted), isFalse);
    });
  });

  group('忙锁按来源', () {
    testWidgets('不同来源可并发，同来源重入被拒409', (tester) async {
      await tester.runAsync(() async {
      // flutter_test绑定默认拦截全部HTTP返回400——本地回环服务需要真实网络
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final got = <String>[];
      final gate = Completer<void>();
      server.listen((req) async {
        final body = await utf8.decoder.bind(req).join();
        got.add(body);
        if (!gate.isCompleted) {
          await gate.future; // 第一条请求挂住，直到放行
        }
        req.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'choices': [
              {
                'message': {'role': 'assistant', 'content': 'ok'},
              }
            ]
          }));
        await req.response.close();
      });
      final cfg = ApiConfig(
        useCustom: true,
        customApiKey: 'k',
        apiBase: 'http://${server.address.host}:${server.port}',
        customModel: 'm',
        maxTokens: 50,
        rpmLimit: 0,
      );
      final api = ApiService();
      Future<dynamic> call(String scope) => TaskScope.run(
          scope,
          () => api.callApi(
              systemPrompt: 's', userPrompt: 'u-$scope', apiConfig: cfg, task: 't'));
      final a = call('scene');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final b = call('adapt');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      final c = call('scene'); // 同来源重入
      final rc = await c;
      expect(rc.statusCode, 409, reason: '同页重入被拒');
      expect(api.isBusy, isTrue);
      gate.complete();
      final ra = await a;
      final rb = await b;
      expect(ra.statusCode, isNot(409), reason: '不同页可并发');
      expect(rb.statusCode, isNot(409), reason: '不同页可并发');
      expect(got.where((x) => x.contains('u-scene')).length, 1);
      expect(got.where((x) => x.contains('u-adapt')).length, 1);
      await server.close(force: true);
      });
    });
  });
}
