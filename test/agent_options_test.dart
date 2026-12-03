import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:remlark/app/app_services.dart';
import 'package:remlark/app/theme/app_palette.dart';
import 'package:remlark/app/theme/app_theme.dart';
import 'package:remlark/data/database.dart';
import 'package:remlark/l10n/app_localizations.dart';
import 'package:remlark/modules/ai/agent_config.dart';
import 'package:remlark/modules/ai/agent_options_controller.dart';
import 'package:remlark/modules/ai/agent_repository.dart';
import 'package:remlark/modules/ai/agents_controller.dart';
import 'package:remlark/modules/ai/codex/codex_environment.dart';
import 'package:remlark/modules/ai/codex/platform/codex_platform.dart';
import 'package:remlark/modules/ai/dsh/dsh_environment.dart';
import 'package:remlark/modules/ai/dsh/platform/dsh_platform.dart';
import 'package:remlark/modules/ai/runtime/agent_options.dart';
import 'package:remlark/modules/ai/runtime/agent_runtime.dart';
import 'package:remlark/modules/ai/ui/agent_model_selector.dart';
import 'package:remlark/utils/crypto_utils.dart';
import 'package:remlark/utils/secret_store.dart';

/// 内存中的假运行环境：用于验证启动 / 延迟检测 / 安装状态变化时的模型列表加载
class _FakeRuntime extends ChangeNotifier implements AgentRuntime {
  _FakeRuntime({this.localVersion, this.options = const AgentOptions([])});

  /// 本机实际安装的版本（loadLocal 读取后写入 installedVersion）
  String? localVersion;

  /// loadOptions 返回的可选项
  AgentOptions options;

  int loadLocalCalls = 0;
  int loadOptionsCalls = 0;

  /// 每次 loadOptions 传入的 force 参数
  final forceFlags = <bool>[];

  @override
  String get displayName => 'Fake';

  @override
  String get notInstalledKey => 'fake.not_installed';

  @override
  bool loaded = false;

  @override
  String? installedVersion;

  @override
  bool get installed => installedVersion != null;

  @override
  String? latestVersion;

  @override
  bool get updateAvailable => false;

  @override
  bool busy = false;

  @override
  String? stageKey;

  @override
  Map<String, Object?> get stageArgs => const {};

  @override
  double? progress;

  @override
  String? error;

  @override
  Future<void> loadLocal() async {
    loadLocalCalls++;
    installedVersion = localVersion;
    loaded = true;
    notifyListeners();
  }

  @override
  Future<void> checkUpdate({bool force = false}) => loadLocal();

  @override
  Future<bool> install() async {
    installedVersion = localVersion ?? '1.0.0';
    loaded = true;
    notifyListeners();
    return true;
  }

  @override
  Future<void> uninstall() async {
    installedVersion = null;
    loaded = true;
    notifyListeners();
  }

  /// 模拟安装进度变化（版本号与 loaded 不变）
  void emitProgress(double value) {
    progress = value;
    notifyListeners();
  }

  /// 模拟运行环境升级到新版本
  void upgradeTo(String version, AgentOptions newOptions) {
    installedVersion = version;
    localVersion = version;
    options = newOptions;
    loaded = true;
    notifyListeners();
  }

  @override
  Future<void> removeAgentData(String agentUuid) async {}

  @override
  Future<AgentOptions> loadOptions(AgentSettings settings, {bool force = false}) async {
    loadOptionsCalls++;
    forceFlags.add(force);
    return options;
  }
}

void main() {
  test('运行环境尚未检测时，AgentOptionsController.load 自动检测本地安装并加载模型列表', () async {
    final runtime = _FakeRuntime(
      localVersion: '1.0.0',
      options: const AgentOptions([
        AgentModelOption(id: 'm1', label: 'Model One', isDefault: true, efforts: ['low', 'high'], defaultEffort: 'high'),
        AgentModelOption(id: 'm2', label: 'Model Two'),
      ]),
    );
    final controller = AgentOptionsController(AgentRuntimes({AgentKind.codex: runtime}));
    addTearDown(controller.dispose);
    const agent = AgentSettings(uuid: 'c1', name: 'Codex', kind: AgentKind.codex, createdAt: 0);

    expect(controller.runtimePending(agent), isTrue);
    expect(controller.supports(agent), isFalse);

    await controller.load(agent);

    expect(runtime.loadLocalCalls, 1);
    expect(runtime.loadOptionsCalls, 1);
    expect(controller.runtimePending(agent), isFalse);
    expect(controller.supports(agent), isTrue);
    expect(controller.of('c1')?.models.map((m) => m.id), ['m1', 'm2']);
  });

  test('运行环境未安装时，检测后不调用 loadOptions，后续安装 / 升级 / 卸载时正确通知与失效缓存', () async {
    final runtime = _FakeRuntime(
      localVersion: null,
      options: const AgentOptions([AgentModelOption(id: 'v1', label: 'V1')]),
    );
    final controller = AgentOptionsController(AgentRuntimes({AgentKind.deepseekCli: runtime}));
    addTearDown(controller.dispose);
    const agent = AgentSettings(uuid: 'd1', name: 'dsh', kind: AgentKind.deepseekCli, createdAt: 0);

    await controller.load(agent);
    expect(runtime.loadLocalCalls, 1);
    expect(runtime.loadOptionsCalls, 0);
    expect(controller.supports(agent), isFalse);
    expect(controller.of('d1'), isNull);

    var notifications = 0;
    controller.addListener(() => notifications++);

    // 下载进度变化不触发多余刷新
    runtime.emitProgress(0.5);
    expect(notifications, 0);

    // 安装完成后通知界面，随后可读取模型
    await runtime.install();
    expect(notifications, 1);
    expect(controller.supports(agent), isTrue);

    await controller.load(agent);
    expect(controller.of('d1')?.models.map((m) => m.id), ['v1']);
    // 新装（版本从无到有）后的首次读取同样强制刷新
    expect(runtime.forceFlags.last, isTrue);

    // 升级版本后自动清理旧缓存，下次读取新模型
    runtime.upgradeTo('2.0.0', const AgentOptions([AgentModelOption(id: 'v2', label: 'V2')]));
    expect(controller.of('d1'), isNull);
    await controller.load(agent);
    expect(controller.of('d1')?.models.map((m) => m.id), ['v2']);
    // 版本变化后的首次读取绕过运行环境自身缓存
    expect(runtime.forceFlags.last, isTrue);
    // 强制刷新只做一次：之后手动清缓存再读取恢复普通读取
    controller.forget('d1');
    await controller.load(agent);
    expect(runtime.forceFlags.last, isFalse);

    // 卸载后不再支持并清理缓存
    await runtime.uninstall();
    expect(controller.supports(agent), isFalse);
    expect(controller.of('d1'), isNull);
  });

  testWidgets('未访问设置页直接打开 AgentModelSelector 时能自动检测并弹出模型列表', (tester) async {
    SecretStore.initForTest(CryptoUtils.randomBytes(32));
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final agents = AgentsController(AgentRepository(db));
    const agent = AgentSettings(uuid: 'c1', name: 'Codex', kind: AgentKind.codex, createdAt: 0);
    await tester.runAsync(() => agents.save(agent));

    final runtime = _FakeRuntime(
      localVersion: '0.163.0',
      options: const AgentOptions([
        AgentModelOption(id: 'gpt-a', label: 'GPT A', isDefault: true, efforts: ['low', 'high'], defaultEffort: 'high'),
        AgentModelOption(id: 'gpt-b', label: 'GPT B', efforts: ['medium']),
      ]),
    );
    final options = AgentOptionsController(AgentRuntimes({AgentKind.codex: runtime}));
    addTearDown(options.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: agents),
          ChangeNotifierProvider.value(value: options),
        ],
        child: MaterialApp(
          theme: AppTheme.build(Brightness.dark, AccentPreset.sage),
          locale: const Locale('zh'),
          supportedLocales: S.supportedLocales,
          localizationsDelegates: const [
            S.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(
            body: AgentModelSelector(
              agents: [agent],
              agent: agent,
              onAgentChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    // 触发首帧回调与异步加载
    await tester.pumpAndSettle();

    expect(runtime.loadLocalCalls, 1);
    expect(runtime.loadOptionsCalls, 1);
    expect(find.text('GPT A'), findsOneWidget);

    // 点击模型芯片应打开下拉菜单并列出所有模型
    await tester.tap(find.text('GPT A'));
    await tester.pumpAndSettle();
    expect(find.text('GPT B'), findsOneWidget);
  });

  testWidgets('终端已打开时后装运行环境，AgentModelSelector 自动感知并拉取模型列表', (tester) async {
    SecretStore.initForTest(CryptoUtils.randomBytes(32));
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    final agents = AgentsController(AgentRepository(db));
    const agent = AgentSettings(uuid: 'd1', name: 'dsh', kind: AgentKind.deepseekCli, createdAt: 0);
    await tester.runAsync(() => agents.save(agent));

    final runtime = _FakeRuntime(
      localVersion: null,
      options: const AgentOptions([
        AgentModelOption(id: 'ds-fast', label: 'DeepSeek Fast', isDefault: true),
        AgentModelOption(id: 'ds-pro', label: 'DeepSeek Pro'),
      ]),
    );
    final options = AgentOptionsController(AgentRuntimes({AgentKind.deepseekCli: runtime}));
    addTearDown(options.dispose);

    await tester.pumpWidget(
      MultiProvider(
        providers: [
          ChangeNotifierProvider.value(value: agents),
          ChangeNotifierProvider.value(value: options),
        ],
        child: MaterialApp(
          theme: AppTheme.build(Brightness.dark, AccentPreset.sage),
          locale: const Locale('zh'),
          supportedLocales: S.supportedLocales,
          localizationsDelegates: const [
            S.delegate,
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          home: Scaffold(
            body: AgentModelSelector(
              agents: [agent],
              agent: agent,
              onAgentChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(runtime.loadOptionsCalls, 0);

    // 在设置页安装完运行环境后，无需重启即可拉取模型列表
    await runtime.install();
    await tester.pumpAndSettle();
    expect(runtime.loadOptionsCalls, 1);
    expect(find.text('DeepSeek Fast'), findsOneWidget);
  });

  test('AppServices.init 启动时读取本机 dsh 与 Codex 安装状态，不进设置页也支持选择模型', () async {
    SecretStore.initForTest(CryptoUtils.randomBytes(32));
    final tmp = Directory.systemTemp.createTempSync('rmk-agent-init-');
    addTearDown(() {
      DshEnvironment.override = null;
      CodexEnvironment.override = null;
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    // 构造本机已安装的 dsh 目录
    final dshEnv = DshEnvironment('${tmp.path}/dsh', DshPlatform.current());
    File(dshEnv.nodeExecutable).createSync(recursive: true);
    File('${DshEnvironment.packageDir(dshEnv.runtimeDir)}/package.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{"version":"1.2.3","bin":{"dsh":"lib/bin.js"}}');
    File('${DshEnvironment.packageDir(dshEnv.runtimeDir)}/lib/bin.js').createSync(recursive: true);
    DshEnvironment.override = dshEnv;

    // 构造本机已安装的 Codex 目录
    final codexEnv = CodexEnvironment('${tmp.path}/codex', CodexPlatform.current());
    File(codexEnv.executable).createSync(recursive: true);
    File(codexEnv.codeModeHostIn(codexEnv.runtimeDir)).createSync(recursive: true);
    File('${codexEnv.runtimeDir}/codex-package.json')
      ..createSync(recursive: true)
      ..writeAsStringSync('{"version":"0.163.0"}');
    CodexEnvironment.override = codexEnv;

    final services = AppServices(AppDatabase(NativeDatabase.memory()));
    addTearDown(services.shutdown);
    await services.init(installKeySnippetName: '系统免密登录');

    expect(services.dsh.loaded, isTrue);
    expect(services.dsh.installed, isTrue);
    expect(services.codex.loaded, isTrue);
    expect(services.codex.installed, isTrue);
    expect(
      services.agentOptions.supports(const AgentSettings(uuid: 'd', name: 'dsh', kind: AgentKind.deepseekCli, createdAt: 0)),
      isTrue,
    );
    expect(
      services.agentOptions.supports(const AgentSettings(uuid: 'c', name: 'Codex', kind: AgentKind.codex, createdAt: 0)),
      isTrue,
    );
  });
}
