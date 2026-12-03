import 'package:flutter/foundation.dart';

import 'agent_config.dart';
import 'agents/openai_models.dart';
import 'runtime/agent_options.dart';
import 'runtime/agent_runtime.dart';

/// 各 Agent 可选的模型与推理强度（按 Agent uuid 缓存），聊天窗口与设置页共用。
/// dsh、Codex 由运行环境读取；OpenAI 兼容 API 从接口的 `/models` 读取模型，推理强度固定为默认
class AgentOptionsController extends ChangeNotifier {
  AgentOptionsController(this._runtimes) {
    for (final MapEntry(key: kind, value: runtime) in _runtimes.entries) {
      _runtimeState[kind] = (runtime.loaded, runtime.installedVersion);
      void listener() => _onRuntimeChanged(kind, runtime);
      _runtimeListeners[runtime] = listener;
      runtime.addListener(listener);
    }
  }

  final AgentRuntimes _runtimes;
  final _options = <String, AgentOptions>{};
  final _errors = <String, String>{};
  final _loading = <String>{};
  final _kinds = <String, AgentKind>{};
  final _generations = <String, int>{};
  // 运行环境版本变化后需要绕过运行环境自身缓存（如 DshAcpService 的可选项缓存）重新读取的 Agent
  final _forceNext = <String>{};
  final _runtimeState = <AgentKind, (bool, String?)>{};
  final _runtimeListeners = <AgentRuntime, VoidCallback>{};
  bool _disposed = false;

  /// Agent [uuid] 已读取的可选项，尚未读取或不支持时为 null
  AgentOptions? of(String uuid) => _options[uuid];

  /// 最近一次读取失败的原因
  String? error(String uuid) => _errors[uuid];

  /// 是否正在读取
  bool loading(String uuid) => _loading.contains(uuid);

  /// 该 Agent 是否支持选择模型（OpenAI 兼容 API，或有运行环境且已安装）
  bool supports(AgentSettings a) => a.kind == AgentKind.openaiApi || (_runtimes.of(a.kind)?.installed ?? false);

  /// 该 Agent 依赖的本地运行环境尚未读取安装状态（需要先检测本机安装状态，再决定能否读取模型）
  bool runtimePending(AgentSettings a) {
    final runtime = _runtimes.of(a.kind);
    return runtime != null && !runtime.loaded;
  }

  /// 读取可选项：OpenAI 兼容 API 查询接口，其他由运行环境读取
  Future<AgentOptions> _read(AgentSettings a, bool force) {
    if (a.kind == AgentKind.openaiApi) return OpenAiModels.options(a.endpoint, a.apiKey);
    return _runtimes.of(a.kind)!.loadOptions(a, force: force);
  }

  /// 读取 Agent [a] 的可选项；若运行环境尚未读取本地安装状态则先读取；已读取过且不是 [force] 时直接返回
  Future<void> load(AgentSettings a, {bool force = false}) async {
    if (_loading.contains(a.uuid)) return;
    final runtime = _runtimes.of(a.kind);
    final needsCheck = runtime != null && !runtime.loaded;
    if (!needsCheck) {
      if (!supports(a)) return;
      if (!force && _options.containsKey(a.uuid)) return;
    }
    _loading.add(a.uuid);
    _kinds[a.uuid] = a.kind;
    _errors.remove(a.uuid);
    _notify();
    int? gen;
    try {
      if (needsCheck) await runtime.loadLocal();
      if (!supports(a) || (!force && _options.containsKey(a.uuid))) return;
      gen = _generations[a.uuid] ?? 0;
      // 版本变化后的首次读取强制刷新，避免升级过程中运行环境缓存了旧版本的可选项
      final result = await _read(a, force || _forceNext.contains(a.uuid));
      // 读取期间若缓存被清空或运行环境已卸载，丢弃过时结果
      if ((_generations[a.uuid] ?? 0) == gen && supports(a)) {
        _options[a.uuid] = result;
        _forceNext.remove(a.uuid);
      }
    } catch (e) {
      if (gen == null || (_generations[a.uuid] ?? 0) == gen) _errors[a.uuid] = '$e';
    } finally {
      _loading.remove(a.uuid);
      _notify();
    }
  }

  /// 运行环境本地检测完成或安装 / 升级 / 卸载导致版本变化时，清理过时缓存并通知界面刷新
  void _onRuntimeChanged(AgentKind kind, AgentRuntime runtime) {
    final prev = _runtimeState[kind];
    final next = (runtime.loaded, runtime.installedVersion);
    if (prev == next) return;
    _runtimeState[kind] = next;
    // 已读取过本地状态后若安装版本变化（新装、升级、卸载），丢弃该类型 Agent 的模型缓存
    if (prev != null && prev.$1 && prev.$2 != next.$2) {
      final uuids = [
        for (final entry in _kinds.entries)
          if (entry.value == kind) entry.key,
      ];
      for (final uuid in uuids) {
        _generations[uuid] = (_generations[uuid] ?? 0) + 1;
        _options.remove(uuid);
        _errors.remove(uuid);
        _forceNext.add(uuid);
      }
    }
    _notify();
  }

  /// 丢弃 Agent [uuid] 的缓存（登录账号变化后，下次使用时重新读取）
  void forget(String uuid) {
    _generations[uuid] = (_generations[uuid] ?? 0) + 1;
    final removedOption = _options.remove(uuid) != null;
    final removedError = _errors.remove(uuid) != null;
    if (removedOption || removedError) _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final entry in _runtimeListeners.entries) {
      entry.key.removeListener(entry.value);
    }
    _runtimeListeners.clear();
    super.dispose();
  }
}
