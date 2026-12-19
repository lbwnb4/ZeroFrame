import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/formatter/id_formatter.dart';
import 'package:flutter_hbb/common/remote_device_policy.dart';
import 'package:flutter_hbb/common/relay_queue_manager.dart';
import 'package:flutter_hbb/common/android_keep_alive.dart';
import 'package:flutter_hbb/common/remoteplay_directory.dart';
import 'package:flutter_hbb/common/screen_watchdog.dart';
import 'package:flutter_hbb/common/widgets/watchdog_sheet.dart';
import 'package:flutter_hbb/common/widgets/remoteplay_consent_card.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/pages/server_page.dart' show checkClickTime;
import 'package:flutter_hbb/models/chat_model.dart';
import 'package:flutter_hbb/models/peer_model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/server_model.dart';
import 'package:get/get.dart';
import 'package:window_manager/window_manager.dart';

const _ink = MyTheme.workspaceInk;
const _paper = MyTheme.workspacePaper;
const _lime = MyTheme.workspaceLime;

enum RemotePlayNetwork {
  loading('读取配置', Icons.sync),
  unconfigured('未配置服务器', Icons.dns_outlined),
  registering('正在登记', Icons.sync),
  expired('设备 ID 已过期', Icons.timer_off_outlined),
  unavailable('本机登记超时', Icons.cloud_off_outlined),
  localServiceUnavailable('本机服务未响应', Icons.link_off),
  ready('已就绪', Icons.check_circle_outline),
  paused('共享服务已暂停', Icons.pause_circle_outline);

  const RemotePlayNetwork(this.label, this.icon);
  final String label;
  final IconData icon;

  static RemotePlayNetwork resolve({
    required bool loaded,
    required String server,
    required bool paused,
    required int state,
    required bool overdue,
    bool deviceIdExpired = false,
    bool? localServiceAvailable,
  }) {
    if (!loaded) return loading;
    if (!validPrivateServer(server)) return unconfigured;
    if (deviceIdExpired) return expired;
    if (paused) return RemotePlayNetwork.paused;
    if (localServiceAvailable == false) return localServiceUnavailable;
    if (state > 0) return ready;
    return state < 0 || overdue ? unavailable : registering;
  }
}

bool validPrivateServer(String value) {
  final address = value.trim();
  if (address.isEmpty ||
      address.toLowerCase() == 'public' ||
      address.contains('://') ||
      address.contains('@') ||
      address.contains('/') ||
      address.contains('?') ||
      address.contains('#')) return false;
  final uri = Uri.tryParse('tcp://$address');
  final host = uri?.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '') ?? '';
  return host.isNotEmpty &&
      host != 'rustdesk.com' &&
      !host.endsWith('.rustdesk.com');
}

enum _Section {
  connect('连接', Icons.north_east),
  devices('设备', Icons.devices_outlined),
  host('共享', Icons.ios_share_outlined),
  messages('消息', Icons.chat_bubble_outline),
  settings('设置', Icons.tune);

  const _Section(this.label, this.icon);
  final String label;
  final IconData icon;
}

enum RemoteConnectionMode {
  desktop('远程控制'),
  terminal('终端'),
  camera('摄像头'),
  tunnel('TCP 隧道');

  const RemoteConnectionMode(this.label);
  final String label;
}

enum _DeviceGroup { account, recent, favorites, nearby }

enum RemoteConnectionAuth {
  deviceId('请求对方确认'),
  sameAccount('同账户免确认'),
  customPassword('自定义密码');

  const RemoteConnectionAuth(this.label);
  final String label;
}

class RemotePlayWorkspace extends StatefulWidget {
  const RemotePlayWorkspace({
    super.key,
    required this.desktop,
    this.messages,
    this.onMessagesOpened,
  });

  final bool desktop;
  final Widget? messages;
  final VoidCallback? onMessagesOpened;

  @override
  State<RemotePlayWorkspace> createState() => RemotePlayWorkspaceState();
}

class RemotePlayWorkspaceState extends State<RemotePlayWorkspace>
    with WindowListener, WidgetsBindingObserver {
  final _remoteId = IDTextEditingController();
  final _search = TextEditingController();
  final _serverModel = gFFI.serverModel;
  var _section = _Section.connect;
  var _savingDeviceId = false;
  var _readingDeviceId = false;
  var _deviceGroup = _DeviceGroup.account;
  var _loaded = false;
  var _discovering = false;
  bool _exiting = false;
  bool _closeDialogOpen = false;
  bool _autoStartEnabled = false;
  bool _savingAutoStart = false;
  bool _configSyncedOnce = false;
  String? _lastControlledByPeerId;
  bool _wasControlled = false;
  bool _controlViewCollapsed = false;
  DateTime? _controlledSince;
  Worker? _userWorker;
  static const _kCloseActionKey = 'remoteplay-close-action';
  Map<String, dynamic> _options = {};
  List<Peer> _discoveredAccountPeers = [];
  List<Peer> _directoryAccountPeers = [];
  Timer? _statusTimer;
  Timer? _discoveryTimer;
  DateTime _lastRegistration = DateTime.now();

  List<Client> get _activeIncomingClients => _serverModel.clients
      .where((c) => !c.disconnected && c.authorized)
      .toList(growable: false);

  bool get _showingControlledView =>
      _activeIncomingClients.isNotEmpty && !_controlViewCollapsed;

  bool get isMessaging => _section == _Section.messages;
  List<_Section> get _sections => [
        if (!bind.isIncomingOnly()) _Section.connect,
        if (!bind.isIncomingOnly()) _Section.devices,
        if (!bind.isOutgoingOnly()) _Section.host,
        if (widget.messages != null) _Section.messages,
        if (!bind.isDisableSettings()) _Section.settings,
      ];

  @override
  void initState() {
    super.initState();
    _section = _sections.first;
    WidgetsBinding.instance.addObserver(this);
    _serverModel.addListener(_onServerModelChanged);
    if (widget.desktop) {
      windowManager.addListener(this);
      platformFFI.registerEventHandler(
        'add_connection',
        'workspace_cm',
        (evt) async => _serverModel.addConnection(evt),
        replace: true,
      );
      platformFFI.registerEventHandler(
        'on_client_remove',
        'workspace_cm',
        (evt) async => _serverModel.onClientRemove(evt),
        replace: true,
      );
      unawaited(_serverModel.updateClientState());
      unawaited(_loadAutoStartState());
      if (Platform.isWindows) {
        unawaited(_ensureTrayRunning());
      }
    }
    _loadOptions();
    unawaited(_refreshLocalDeviceId());
    bind.mainCheckConnectStatus();
    _userWorker = ever(gFFI.userModel.userName, (_) {
      if (gFFI.userModel.isLogin) {
        unawaited(_refreshDiscoveredAccountPeers(scan: true));
      } else if (mounted) {
        ScreenWatchdogService.instance.stop();
        setState(() {
          _discoveredAccountPeers = [];
          _directoryAccountPeers = [];
        });
      }
    });
    unawaited(_initAccountAndPeers());
    _statusTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!isValidDeviceId(trimID(_serverModel.serverId.text))) {
        unawaited(_refreshLocalDeviceId());
      }
      if (_serverModel.connectStatus > 0) _lastRegistration = DateTime.now();
      if (_section != _Section.settings &&
          _serverModel.connectStatus > 0 &&
          _network == RemotePlayNetwork.unconfigured) _loadOptions();
      if (mounted) setState(() {});
    });
    _discoveryTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (gFFI.userModel.isLogin && !_discovering) {
        unawaited(_refreshDiscoveredAccountPeers(scan: true));
      }
    });
    bind.mainLoadRecentPeers();
  }

  Future<void> _initAccountAndPeers() async {
    gFFI.userModel.refreshCurrentUser();
    if (!mounted) return;
    if (gFFI.userModel.isLogin) {
      await _refreshDiscoveredAccountPeers(scan: true);
    }
  }

  void _onServerModelChanged() {
    final activeClients = _activeIncomingClients;
    final active = activeClients.isNotEmpty;
    if (active && !_wasControlled) {
      _wasControlled = true;
      _controlViewCollapsed = false;
      _controlledSince = DateTime.now();
      _lastControlledByPeerId = activeClients.first.peerId;
      if (_sections.contains(_Section.connect)) {
        _section = _Section.connect;
      }
    } else if (!active && _wasControlled) {
      final endedPeer = _lastControlledByPeerId;
      _wasControlled = false;
      _controlViewCollapsed = false;
      _controlledSince = null;
      _lastControlledByPeerId = null;
      if (endedPeer != null && endedPeer.isNotEmpty) {
        unawaited(_reportControlledSessionEnded(endedPeer));
      }
    }
    if (mounted) setState(() {});
  }

  Future<void> _syncDeviceConfigToCloud() async {
    if (!gFFI.userModel.isLogin) return;
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    final myId = (await bind.mainGetMyId()).trim();
    if (token.isEmpty || myId.isEmpty) return;
    final codecRaw =
        bind.mainGetUserDefaultOption(key: kOptionCodecPreference).trim();
    final fpsRaw = bind.mainGetUserDefaultOption(key: 'custom-fps').trim();
    final customPwd =
        (_options[kOptionRemotePlayCustomPassword] as String? ?? '').trim();
    final customPwdExpires =
        (_options[kOptionRemotePlayCustomPasswordExpires] as String? ?? '')
            .trim();
    final hasActiveCustomPwd =
        customPwd.isNotEmpty && !isCredentialExpired(customPwdExpires);
    final accessMode =
        hasActiveCustomPwd ? 'custom_password' : 'account_direct';
    await RemotePlayDirectoryClient.syncConfig(
      token: token,
      deviceId: myId,
      accessMode: accessMode,
      defaultFps: int.tryParse(fpsRaw) ?? 0,
      defaultCodec: codecRaw.isEmpty ? 'auto' : codecRaw,
    );
  }

  Future<void> _reportOutboundSession(String targetId) async {
    if (!gFFI.userModel.isLogin) return;
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    final myId = (await bind.mainGetMyId()).trim();
    if (token.isEmpty || myId.isEmpty) return;
    final relayPref = bind
        .mainGetLocalOption(key: kOptionRemotePlayRelayTransport)
        .trim()
        .toLowerCase();
    final connType = relayPref == 'udp' ? 'RELAY_UDP' : 'P2P_UDP';
    await RemotePlayDirectoryClient.reportSession(
      token: token,
      controllerId: myId,
      controlledId: targetId,
      connType: connType,
      event: 'start',
    );
  }

  Future<void> _reportControlledSessionEnded(String controllerId) async {
    if (!gFFI.userModel.isLogin) return;
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    final myId = (await bind.mainGetMyId()).trim();
    if (token.isEmpty || myId.isEmpty) return;
    await RemotePlayDirectoryClient.reportSession(
      token: token,
      controllerId: controllerId,
      controlledId: myId,
      connType: 'P2P_UDP',
      event: 'end',
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_initAccountAndPeers());
    }
  }

  Future<void> _refreshLocalDeviceId() async {
    if (_readingDeviceId || _savingDeviceId) return;
    _readingDeviceId = true;
    try {
      await _serverModel.fetchID();
    } catch (error) {
      debugPrint('Unable to read the local device ID: $error');
    } finally {
      _readingDeviceId = false;
    }
  }

  @override
  void dispose() {
    _statusTimer?.cancel();
    _discoveryTimer?.cancel();
    _userWorker?.dispose();
    _serverModel.removeListener(_onServerModelChanged);
    WidgetsBinding.instance.removeObserver(this);
    if (widget.desktop) {
      platformFFI.unregisterEventHandler('add_connection', 'workspace_cm');
      platformFFI.unregisterEventHandler('on_client_remove', 'workspace_cm');
      windowManager.removeListener(this);
    }
    for (final controller in [
      _remoteId,
      _search,
    ]) {
      controller.dispose();
    }
    super.dispose();
  }

  Future<void> _ensureTrayRunning() async {
    if (!Platform.isWindows) return;
    try {
      await Process.start(
        Platform.resolvedExecutable,
        const ['--tray'],
        mode: ProcessStartMode.detached,
      );
    } catch (error) {
      debugPrint('Failed to ensure tray process: $error');
    }
  }

  Future<void> _minimizeToTray() async {
    await _ensureTrayRunning();
    await windowManager.hide();
  }

  Future<void> _stopUserTrayProcess() async {
    if (!Platform.isWindows) return;
    try {
      await Process.run(
        'powershell',
        const [
          '-NoProfile',
          '-WindowStyle',
          'Hidden',
          '-Command',
          r'''Get-CimInstance Win32_Process -Filter "Name='ZeroFrame.exe'" | Where-Object { $_.CommandLine -like '*--tray*' } | ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }''',
        ],
      ).timeout(const Duration(seconds: 2));
    } catch (_) {}
  }

  Future<void> _exitApp() async {
    if (_exiting) return;
    _exiting = true;
    try {
      final activeClients = _serverModel.clients
          .where((c) => !c.disconnected)
          .toList(growable: false);
      if (activeClients.isNotEmpty) {
        for (final client in activeClients) {
          bind.cmCloseConnection(connId: client.id);
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
      await bind.mainOnMainWindowClose().timeout(const Duration(seconds: 2));
      await _stopUserTrayProcess();
    } catch (error) {
      debugPrint('Main window shutdown cleanup failed: $error');
    } finally {
      // Destroying the Flutter window can end its platform loop before the
      // method call returns. Exit directly so closing always stops the app.
      exit(0);
    }
  }

  Future<void> _handleCloseRequest() async {
    if (!widget.desktop || !Platform.isWindows) {
      await _exitApp();
      return;
    }
    final pref = bind.mainGetLocalOption(key: _kCloseActionKey).trim();
    if (pref == 'tray') {
      await _minimizeToTray();
      return;
    }
    if (pref == 'exit') {
      await _exitApp();
      return;
    }
    if (_closeDialogOpen || !mounted) return;
    _closeDialogOpen = true;
    try {
      final result = await _showCloseConfirmDialog();
      if (result == null) return;
      if (result.remember) {
        await bind.mainSetLocalOption(
          key: _kCloseActionKey,
          value: result.action,
        );
        if (mounted) setState(() {});
      }
      if (result.action == 'tray') {
        await _minimizeToTray();
      } else {
        await _exitApp();
      }
    } finally {
      _closeDialogOpen = false;
    }
  }

  Future<({String action, bool remember})?> _showCloseConfirmDialog() async {
    var selected = 'tray';
    var remember = false;
    final dark = Theme.of(context).brightness == Brightness.dark;
    return showDialog<({String action, bool remember})>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          contentPadding: EdgeInsets.zero,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18),
          ),
          clipBehavior: Clip.antiAlias,
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Container(
                  color: _ink,
                  padding:
                      const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                  child: Row(
                    children: [
                      Container(
                        width: 28,
                        height: 28,
                        decoration: BoxDecoration(
                          color: _lime,
                          borderRadius: BorderRadius.circular(8),
                        ),
                        child: const Icon(
                          Icons.close_fullscreen_rounded,
                          color: _ink,
                          size: 16,
                        ),
                      ),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Text(
                          '关闭 $kProductDisplayName',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      IconButton(
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(),
                        icon: const Icon(Icons.close,
                            color: Colors.white70, size: 18),
                        onPressed: () => Navigator.of(ctx).pop(),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 16, 18, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Text(
                        '点击关闭按钮时，你希望如何处理？',
                        style: TextStyle(
                          fontSize: 13,
                          color: dark ? Colors.white70 : Colors.black54,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _closeOptionTile(
                        selected: selected == 'tray',
                        icon: Icons.south_east_rounded,
                        title: '最小化到系统托盘（推荐）',
                        subtitle: '隐藏主窗口到右下角托盘图标，点击可随时恢复，保持远程待机',
                        dark: dark,
                        onTap: () => setDialogState(() => selected = 'tray'),
                      ),
                      const SizedBox(height: 8),
                      _closeOptionTile(
                        selected: selected == 'exit',
                        icon: Icons.power_settings_new_rounded,
                        title: '退出主程序',
                        subtitle: '关闭主界面并退出托盘进程（系统服务仍可后台接收远控）',
                        dark: dark,
                        onTap: () => setDialogState(() => selected = 'exit'),
                      ),
                      const SizedBox(height: 10),
                      InkWell(
                        borderRadius: BorderRadius.circular(8),
                        onTap: () =>
                            setDialogState(() => remember = !remember),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 4),
                          child: Row(
                            children: [
                              Checkbox(
                                value: remember,
                                visualDensity: VisualDensity.compact,
                                activeColor: MyTheme.accent,
                                onChanged: (v) => setDialogState(
                                    () => remember = v ?? false),
                              ),
                              const SizedBox(width: 4),
                              Expanded(
                                child: Text(
                                  '记住我的选择，下次关闭不再询问',
                                  style: TextStyle(
                                    fontSize: 12.5,
                                    color:
                                        dark ? Colors.white70 : Colors.black87,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          OutlinedButton(
                            onPressed: () => Navigator.of(ctx).pop(),
                            child: const Text('取消'),
                          ),
                          const SizedBox(width: 10),
                          FilledButton(
                            style: FilledButton.styleFrom(
                              backgroundColor: selected == 'exit'
                                  ? const Color(0xffdc2626)
                                  : MyTheme.accent,
                              foregroundColor: Colors.white,
                            ),
                            onPressed: () => Navigator.of(ctx)
                                .pop((action: selected, remember: remember)),
                            child: Text(
                                selected == 'tray' ? '最小化到托盘' : '退出程序'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _closeOptionTile({
    required bool selected,
    required IconData icon,
    required String title,
    required String subtitle,
    required bool dark,
    required VoidCallback onTap,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: selected
              ? (dark ? const Color(0xff26332a) : const Color(0xfff2f6ea))
              : (dark ? const Color(0xff232724) : const Color(0xfff7f6f1)),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: selected
                ? MyTheme.accent
                : (dark ? Colors.white12 : const Color(0xffdddcd3)),
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              selected
                  ? Icons.radio_button_checked_rounded
                  : Icons.radio_button_off_rounded,
              size: 19,
              color: selected
                  ? MyTheme.accent
                  : (dark ? Colors.white38 : Colors.black38),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(icon,
                          size: 15,
                          color: dark ? Colors.white : _ink),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          title,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                            color: dark ? Colors.white : _ink,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 1.35,
                      color: dark ? Colors.white60 : Colors.black54,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _legacyStartupLnkPath() {
    final programData =
        Platform.environment['PROGRAMDATA'] ?? r'C:\ProgramData';
    return '$programData\\Microsoft\\Windows\\Start Menu\\Programs\\Startup\\ZeroFrame Tray.lnk';
  }

  Future<void> _loadAutoStartState() async {
    if (!Platform.isWindows) return;
    try {
      final res = await Process.run('reg', const [
        'query',
        r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run',
        '/v',
        'ZeroFrame',
      ]);
      final hasReg = res.exitCode == 0;
      final hasLegacy = File(_legacyStartupLnkPath()).existsSync();
      if (mounted) {
        setState(() => _autoStartEnabled = hasReg || hasLegacy);
      }
    } catch (_) {}
  }

  Future<void> _setAutoStart(bool enabled) async {
    if (!Platform.isWindows || _savingAutoStart) return;
    setState(() => _savingAutoStart = true);
    try {
      final exePath = Platform.resolvedExecutable;
      final legacyLnk = _legacyStartupLnkPath();
      if (enabled) {
        await Process.run('reg', [
          'add',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run',
          '/v',
          'ZeroFrame',
          '/t',
          'REG_SZ',
          '/d',
          '"$exePath" --tray',
          '/f',
        ]);
        if (bind.mainIsInstalled()) {
          final qc = await Process.run('sc.exe', const ['qc', 'ZeroFrame']);
          final out = qc.stdout.toString();
          if (qc.exitCode == 0 && !out.contains('AUTO_START')) {
            await Process.run('powershell', const [
              '-NoProfile',
              '-WindowStyle',
              'Hidden',
              '-Command',
              "Start-Process sc.exe -ArgumentList 'config ZeroFrame start= auto' -Verb RunAs -WindowStyle Hidden -Wait",
            ]);
          }
        }
        showToast('已开启开机自启动');
      } else {
        await Process.run('reg', const [
          'delete',
          r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run',
          '/v',
          'ZeroFrame',
          '/f',
        ]);
        final hasLegacy = File(legacyLnk).existsSync();
        var needServiceDemand = false;
        if (bind.mainIsInstalled()) {
          final qc = await Process.run('sc.exe', const ['qc', 'ZeroFrame']);
          if (qc.exitCode == 0 && qc.stdout.toString().contains('AUTO_START')) {
            needServiceDemand = true;
          }
        }
        if (hasLegacy || needServiceDemand) {
          final parts = <String>[
            if (needServiceDemand) 'sc config ZeroFrame start= demand',
            if (hasLegacy) 'del /f /q "$legacyLnk"',
          ];
          final cmdArg = '/c ${parts.join(' & ')}';
          await Process.run('powershell', [
            '-NoProfile',
            '-WindowStyle',
            'Hidden',
            '-Command',
            "Start-Process cmd.exe -ArgumentList '${cmdArg.replaceAll("'", "''")}' -Verb RunAs -WindowStyle Hidden -Wait",
          ]);
        }
        showToast('已关闭开机自启动');
      }
      await _loadAutoStartState();
    } catch (e) {
      debugPrint('Failed to update autostart: $e');
      showToast('更新开机自启动失败');
    } finally {
      if (mounted) setState(() => _savingAutoStart = false);
    }
  }

  @override
  void onWindowClose() {
    unawaited(_handleCloseRequest());
  }

  void _reloadStoredAccountPeers() {
    final account = gFFI.userModel.userName.value.trim().toLowerCase();
    if (account.isEmpty) {
      if (mounted) setState(() => _discoveredAccountPeers = []);
      return;
    }
    final raw =
        bind.mainGetLocalOption(key: '$kAccountPeersPrefix$account').trim();
    if (raw.isEmpty) {
      if (mounted) setState(() => _discoveredAccountPeers = []);
      return;
    }
    try {
      final list = (jsonDecode(raw) as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map((item) => Peer.fromJson({
                'id': item['id'] ?? '',
                'hostname': item['hostname'] ?? '',
                'username': item['username'] ?? '',
                'platform': item['platform'] ?? '',
                'alias': '',
              }))
          .where((p) => p.id.isNotEmpty)
          .toList();
      if (mounted) setState(() => _discoveredAccountPeers = list);
    } catch (_) {}
  }

  Future<void> _refreshDiscoveredAccountPeers({bool scan = false}) async {
    _reloadStoredAccountPeers();
    if (!scan || _discovering) return;
    if (mounted) setState(() => _discovering = true);
    try {
      await _syncDirectoryPeers();
      await bind.mainDiscover();
      await bind.mainLoadLanPeers();
      _reloadStoredAccountPeers();
    } finally {
      if (mounted) setState(() => _discovering = false);
    }
  }

  Future<void> _syncDirectoryPeers() async {
    if (_savingDeviceId) return;
    if (!gFFI.userModel.isLogin) {
      if (mounted && _directoryAccountPeers.isNotEmpty) {
        setState(() => _directoryAccountPeers = []);
      }
      return;
    }
    final myId = (await bind.mainGetMyId()).trim();
    var dirToken =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    if (dirToken.isEmpty) {
      final localPassword =
          bind.mainGetLocalOption(key: kOptionRemotePlayAccountToken).trim();
      final account = gFFI.userModel.userName.value.trim();
      if (account.isNotEmpty && localPassword.isNotEmpty) {
        final loginRes = await RemotePlayDirectoryClient.login(
          account: account,
          password: localPassword,
          deviceId: myId,
        );
        if (loginRes.ok && loginRes.token.isNotEmpty) {
          dirToken = loginRes.token;
          await bind.mainSetLocalOption(
              key: kOptionRemotePlayDirectoryToken, value: dirToken);
          unawaited(bind.mainSetOption(
              key: kOptionRemotePlayDirectoryToken, value: dirToken));
          ScreenWatchdogService.instance.syncAuth(
            token: dirToken,
            deviceId: myId,
            deviceName: RemotePlayDirectoryClient.currentHostname(),
          );
          if (mounted) {
            setState(() => _directoryAccountPeers = loginRes.devices);
          }
          return;
        }
      }
    }
    if (dirToken.isEmpty) return;
    if (!_configSyncedOnce) {
      unawaited(bind.mainSetOption(
          key: kOptionRemotePlayDirectoryToken, value: dirToken));
    }
    ScreenWatchdogService.instance.syncAuth(
      token: dirToken,
      deviceId: myId,
      deviceName: RemotePlayDirectoryClient.currentHostname(),
    );
    final peers = await RemotePlayDirectoryClient.heartbeat(
      token: dirToken,
      deviceId: _deviceIdExpiryStatus(myId) == '已过期' ? '' : myId,
    );
    if (peers != null) {
      if (!_configSyncedOnce) {
        _configSyncedOnce = true;
        unawaited(_syncDeviceConfigToCloud());
      }
      if (mounted) {
        setState(() => _directoryAccountPeers = peers);
      }
    }
  }

  Future<void> _loadOptions() async {
    try {
      final options = Map<String, dynamic>.from(
          jsonDecode(await bind.mainGetOptions()) as Map);
      if (!mounted) return;
      setState(() {
        _options = options;
        _loaded = true;
        _lastRegistration = DateTime.now();
      });
    } catch (_) {
      if (mounted) setState(() => _loaded = true);
    }
  }

  void openMessages() => _select(_Section.messages);
  void openSettings() => _select(_Section.settings);

  void _select(_Section section) {
    if (!_sections.contains(section)) return;
    if (_section == section) {
      if (section == _Section.connect && _activeIncomingClients.isNotEmpty) {
        setState(() => _controlViewCollapsed = !_controlViewCollapsed);
      } else if (_showingControlledView) {
        setState(() => _controlViewCollapsed = true);
      }
      return;
    }
    setState(() {
      _section = section;
      if (_activeIncomingClients.isNotEmpty) {
        _controlViewCollapsed = section != _Section.connect;
      }
    });
    if (section == _Section.messages) widget.onMessagesOpened?.call();
    if (section == _Section.connect && gFFI.userModel.isLogin) {
      unawaited(_refreshDiscoveredAccountPeers(scan: true));
    }
    if (section == _Section.devices) _loadDeviceGroup();
    if (section == _Section.settings && !_loaded) _loadOptions();
  }

  RemotePlayNetwork get _network => RemotePlayNetwork.resolve(
        loaded: _loaded,
        server: kBuiltinRendezvousServer,
        paused: widget.desktop
            ? _options[kOptionStopService] == 'Y'
            : !_serverModel.isStart,
        state: _serverModel.connectStatus,
        localServiceAvailable: _serverModel.localServiceAvailable,
        deviceIdExpired: _deviceIdExpiryStatus(
                _serverModel.serverId.text.replaceAll(' ', '')) ==
            '已过期',
        overdue: DateTime.now().difference(_lastRegistration).inSeconds >= 20,
      );

  Future<void> _openAccountLogin() async {
    final accountController = TextEditingController(
      text: gFFI.userModel.displayNameOrUserName,
    );
    final passwordController = TextEditingController();
    final confirmPasswordController = TextEditingController();
    var obscure = true;
    var isRegister = false;
    var submitting = false;
    String? error;
    DirectoryLoginResult? authResult;
    var finalAccount = '';
    var finalPassword = '';
    var finalIsRegister = false;

    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          Future<void> submit() async {
            if (submitting) return;
            final account = accountController.text.trim();
            final password = passwordController.text.trim();
            final confirm = confirmPasswordController.text.trim();
            if (account.isEmpty || password.isEmpty) {
              setDialogState(() => error = '请输入账号和密码');
              return;
            }
            if (isRegister) {
              if (account.runes.length < 3 || account.runes.length > 32) {
                setDialogState(() => error = '账号名长度需在 3~32 个字符之间');
                return;
              }
              if (RegExp(r'\s').hasMatch(account)) {
                setDialogState(() => error = '账号名不能包含空格');
                return;
              }
              if (password.runes.length < 6) {
                setDialogState(() => error = '注册密码长度至少为 6 位');
                return;
              }
              if (password.toLowerCase() == account.toLowerCase()) {
                setDialogState(() => error = '密码不能与账号名相同，请设置更安全的密码');
                return;
              }
              if (password != confirm) {
                setDialogState(() => error = '两次输入的密码不一致');
                return;
              }
            }

            setDialogState(() {
              submitting = true;
              error = null;
            });
            try {
              final myId = (await bind.mainGetMyId()).trim();
              final res = isRegister
                  ? await RemotePlayDirectoryClient.register(
                      account: account,
                      password: password,
                      deviceId: myId,
                    )
                  : await RemotePlayDirectoryClient.login(
                      account: account,
                      password: password,
                      deviceId: myId,
                    );
              if (!res.ok || res.token.isEmpty) {
                setDialogState(() {
                  submitting = false;
                  error = res.reachable
                      ? (res.error.isEmpty ? '账号目录未返回会话凭证' : res.error)
                      : '无法连接账号目录，请检查本机网络';
                });
                return;
              }
              authResult = res;
              finalAccount = account;
              finalPassword = password;
              finalIsRegister = isRegister;
              if (dialogContext.mounted) {
                Navigator.pop(dialogContext, true);
              }
            } catch (_) {
              setDialogState(() {
                submitting = false;
                error = '请求失败，请检查网络后重试';
              });
            }
          }

          return AlertDialog(
            title: Text(isRegister ? '注册新账户' : '登录账户'),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SegmentedButton<bool>(
                      segments: const [
                        ButtonSegment<bool>(
                          value: false,
                          label: Text('登录账号'),
                          icon: Icon(Icons.login, size: 16),
                        ),
                        ButtonSegment<bool>(
                          value: true,
                          label: Text('注册新账号'),
                          icon: Icon(Icons.person_add_alt_1, size: 16),
                        ),
                      ],
                      selected: {isRegister},
                      onSelectionChanged: submitting
                          ? null
                          : (sel) => setDialogState(() {
                                isRegister = sel.first;
                                error = null;
                              }),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      isRegister
                          ? '账号名全局唯一不可重名，请设置至少 6 位独立密码以保护你的设备。'
                          : '两端设备登录相同的账号与密码后，即可免确认直接远控。',
                      style: const TextStyle(fontSize: 12.5),
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: accountController,
                      enabled: !submitting,
                      autofocus: true,
                      decoration: InputDecoration(
                        labelText: isRegister ? '账号（3~32位，不可与已有账号重名）' : '账号',
                        prefixIcon: const Icon(Icons.person_outline),
                        border: const OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: passwordController,
                      enabled: !submitting,
                      obscureText: obscure,
                      decoration: InputDecoration(
                        labelText: isRegister ? '密码（至少 6 位，不能与账号相同）' : '密码',
                        prefixIcon: const Icon(Icons.lock_outline),
                        border: const OutlineInputBorder(),
                        suffixIcon: IconButton(
                          icon: Icon(obscure
                              ? Icons.visibility_outlined
                              : Icons.visibility_off),
                          onPressed: () =>
                              setDialogState(() => obscure = !obscure),
                        ),
                      ),
                      onSubmitted: (_) {
                        if (!isRegister) submit();
                      },
                    ),
                    if (isRegister) ...[
                      const SizedBox(height: 12),
                      TextField(
                        controller: confirmPasswordController,
                        enabled: !submitting,
                        obscureText: obscure,
                        decoration: const InputDecoration(
                          labelText: '确认密码',
                          prefixIcon: Icon(Icons.verified_user_outlined),
                          border: OutlineInputBorder(),
                        ),
                        onSubmitted: (_) => submit(),
                      ),
                    ],
                    if (error != null) ...[
                      const SizedBox(height: 10),
                      Text(
                        error!,
                        style: TextStyle(
                          color: Theme.of(dialogContext).colorScheme.error,
                          fontSize: 12.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: submitting
                    ? null
                    : () => Navigator.pop(dialogContext, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: submitting ? null : submit,
                child: submitting
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(isRegister ? '注册并登录' : '登录'),
              ),
            ],
          );
        },
      ),
    );
    accountController.dispose();
    passwordController.dispose();
    confirmPasswordController.dispose();
    if (ok == true && authResult != null) {
      await gFFI.userModel.loginLocalAccount(
        account: finalAccount,
        password: finalPassword,
        directoryToken: authResult!.token,
      );
      if (mounted) {
        setState(() => _directoryAccountPeers = authResult!.devices);
      }
      showToast(finalIsRegister
          ? '注册成功并已登录：$finalAccount'
          : '已登录账户：$finalAccount');
      unawaited(_refreshDiscoveredAccountPeers(scan: true));
      if (mounted) setState(() {});
    }
  }

  Future<void> _connect([
    String? deviceId,
    RemoteConnectionMode mode = RemoteConnectionMode.desktop,
    RemoteConnectionAuth auth = RemoteConnectionAuth.deviceId,
    String password = '',
  ]) async {
    final id = (deviceId ?? _remoteId.id).trim().replaceAll(' ', '');
    if (!isValidDeviceId(id)) {
      showToast('请输入 8 位数字设备 ID');
      return;
    }
    final credentialKey = '$kPendingCredentialPrefix$id';
    final secret = password.trim();
    final usePassword =
        auth == RemoteConnectionAuth.customPassword || secret.isNotEmpty;
    final isKnownAccountPeer =
        gFFI.userModel.isLogin && _mergedAccountPeers().any((peer) => peer.id == id);
    final useSameAccount = !usePassword &&
        (deviceId != null
            ? isKnownAccountPeer
            : (auth == RemoteConnectionAuth.sameAccount ||
                (auth == RemoteConnectionAuth.deviceId && isKnownAccountPeer)));
    if (useSameAccount) {
      if (!gFFI.userModel.isLogin) {
        showToast('请先登录账户，或使用设备 ID 请求对方确认');
        await _openAccountLogin();
        return;
      }
      await bind.mainSetLocalOption(key: credentialKey, value: '');
    } else if (usePassword) {
      if (secret.isEmpty) {
        showToast('请输入对方设备的访问密码');
        return;
      }
      await bind.mainSetLocalOption(
        key: credentialKey,
        value: jsonEncode({
          'type': 'password',
          'value': secret,
        }),
      );
    } else {
      await bind.mainSetLocalOption(
        key: credentialKey,
        value: jsonEncode({
          'type': 'device-id',
          'value': '',
        }),
      );
    }
    if (!mounted) return;
    final slotGranted = await RelayQueueManager.ensureSlotOrQueue(
      context,
      peerId: id,
    );
    if (!slotGranted || !mounted) return;
    connect(context, id,
        isFileTransfer: false,
        isTerminal: mode == RemoteConnectionMode.terminal,
        isTcpTunneling: mode == RemoteConnectionMode.tunnel,
        isViewCamera: mode == RemoteConnectionMode.camera);
  }

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final background = dark ? const Color(0xff1d211e) : _paper;
    final body = ColoredBox(color: background, child: _body());
    return WillPopScope(
      onWillPop: () async {
        if (widget.desktop || _section == _sections.first) return true;
        _select(_sections.first);
        return false;
      },
      child: Scaffold(
        backgroundColor: background,
        body: SafeArea(
          child: Column(
            children: [
              _header(),
              if (widget.desktop &&
                  _loaded &&
                  _options[kOptionStopService] == 'Y')
                _serviceStoppedBanner()
              else if (widget.desktop &&
                  Platform.isWindows &&
                  _loaded &&
                  !bind.isDisableInstallation() &&
                  bind.mainIsInstalled() &&
                  !bind.mainIsInstalledDaemon(prompt: false))
                _windowsDaemonMissingBanner(),
              if (_activeIncomingClients.isNotEmpty && _controlViewCollapsed)
                _controlledBanner(_activeIncomingClients),
              Expanded(
                child: widget.desktop
                    ? Row(children: [_rail(), Expanded(child: body)])
                    : body,
              ),
            ],
          ),
        ),
        bottomNavigationBar: widget.desktop || _sections.length < 2
            ? null
            : NavigationBarTheme(
                data: const NavigationBarThemeData(
                  labelTextStyle:
                      MaterialStatePropertyAll(TextStyle(color: Colors.white)),
                ),
                child: NavigationBar(
                  backgroundColor: _ink,
                  indicatorColor: _lime,
                  height: 70,
                  selectedIndex: _sections.indexOf(_section),
                  onDestinationSelected: (index) => _select(_sections[index]),
                  destinations: [
                    for (final section in _sections)
                      NavigationDestination(
                        label: section.label,
                        icon: Icon(section.icon, color: Colors.white70),
                        selectedIcon: Icon(section.icon, color: _ink),
                      ),
                  ],
                ),
              ),
      ),
    );
  }

  Widget _header() {
    final mark = Row(
      children: [
        Container(
          width: 27,
          height: 27,
          decoration: BoxDecoration(
              color: _lime, borderRadius: BorderRadius.circular(7)),
          child: const Icon(Icons.south_west, size: 17, color: _ink),
        ),
        const SizedBox(width: 9),
        const Text(kProductDisplayName,
            style: TextStyle(
              color: Colors.white,
              fontSize: 17,
              fontWeight: FontWeight.w800,
            )),
      ],
    );
    return ColoredBox(
      color: _ink,
      child: Row(
        children: [
          Expanded(
            child: widget.desktop
                ? DragToMoveArea(
                    child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    child: mark,
                  ))
                : Padding(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 15, vertical: 10),
                    child: mark,
                  ),
          ),
          Obx(() {
            final signedIn = gFFI.userModel.isLogin;
            final label =
                signedIn ? gFFI.userModel.displayNameOrUserName : '登录账户';
            return TextButton.icon(
              onPressed: signedIn
                  ? () => _select(_Section.settings)
                  : _openAccountLogin,
              style: TextButton.styleFrom(
                  foregroundColor: signedIn ? _lime : Colors.white),
              icon:
                  Icon(signedIn ? Icons.account_circle : Icons.login, size: 16),
              label: Text(label),
            );
          }),
          ListenableBuilder(
            listenable: _serverModel,
            builder: (context, _) {
              final status = _network;
              return TextButton.icon(
                onPressed: () => _select(_Section.settings),
                style: TextButton.styleFrom(
                    foregroundColor: status == RemotePlayNetwork.ready
                        ? _lime
                        : Colors.white70),
                icon: Icon(status.icon, size: 15),
                label: Text(status.label),
              );
            },
          ),
          if (widget.desktop) ...[
            _windowAction(Icons.remove, '最小化', windowManager.minimize),
            _windowAction(Icons.crop_square, '最大化或还原', () async {
              if (await windowManager.isMaximized()) {
                await windowManager.unmaximize();
              } else {
                await windowManager.maximize();
              }
            }),
            _windowAction(Icons.close, '关闭', _handleCloseRequest),
          ],
        ],
      ),
    );
  }

  Widget _windowAction(IconData icon, String label, VoidCallback action) =>
      SizedBox(
          width: 42,
          height: 39,
          child: IconButton(
            iconSize: 17,
            tooltip: label,
            icon: Icon(icon, color: Colors.white70),
            onPressed: action,
          ));

  Widget _rail() => Container(
        width: 88,
        color: _ink,
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 12),
        child: Column(children: [
          for (final section in _sections)
            Padding(
              padding: const EdgeInsets.only(bottom: 5),
              child: TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: section == _section ? _ink : Colors.white70,
                  backgroundColor:
                      section == _section ? _lime : Colors.transparent,
                  minimumSize: const Size(70, 62),
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(12)),
                ),
                onPressed: () => _select(section),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  Icon(section.icon, size: 20),
                  const SizedBox(height: 5),
                  Text(section.label),
                ]),
              ),
            ),
        ]),
      );

  Widget _controlledBanner(List<Client> clients) {
    final first = clients.first;
    final name = first.name.trim().isEmpty ? first.peerId : first.name.trim();
    final label = clients.length > 1
        ? '正在被 $name 等 ${clients.length} 台设备控制'
        : '正在被 $name 控制';
    return Material(
      color: const Color(0xff14532d),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
        child: Row(
          children: [
            Container(
              width: 8,
              height: 8,
              decoration: const BoxDecoration(
                color: Color(0xff4ade80),
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: _lime,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () => setState(() {
                if (_sections.contains(_Section.connect)) {
                  _section = _Section.connect;
                }
                _controlViewCollapsed = false;
              }),
              child: const Text('查看详情', style: TextStyle(fontSize: 12)),
            ),
            const SizedBox(width: 4),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: const Color(0xfffca5a5),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () {
                for (final c in clients) {
                  bind.cmCloseConnection(connId: c.id);
                }
              },
              child: const Text('断开', style: TextStyle(fontSize: 12)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _serviceStoppedBanner() {
    return Material(
      color: const Color(0xff92400e),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            const Icon(Icons.pause_circle_outline_rounded,
                color: Color(0xfffde68a), size: 18),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '本机共享服务已暂停，手机及其他设备当前无法连接此电脑',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: _lime,
                foregroundColor: _ink,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () async {
                await bind.mainSetOption(key: kOptionStopService, value: '');
                await _loadOptions();
                showToast('已重新开启本机共享服务');
              },
              child: const Text('立即开启',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _windowsDaemonMissingBanner() {
    return Material(
      color: const Color(0xff92400e),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        child: Row(
          children: [
            const Icon(Icons.admin_panel_settings_outlined,
                color: Color(0xfffde68a), size: 18),
            const SizedBox(width: 8),
            const Expanded(
              child: Text(
                '系统服务未启动（锁屏密码与软件提权界面将无法控制）',
                style: TextStyle(
                  color: Colors.white,
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                ),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: _lime,
                foregroundColor: _ink,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                minimumSize: const Size(0, 28),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: () async {
                await start_service(true);
              },
              child: const Text('一键安装并启动服务',
                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _controlledView(List<Client> clients) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final elapsed = _controlledSince == null
        ? Duration.zero
        : DateTime.now().difference(_controlledSince!);
    final mm = elapsed.inMinutes.toString().padLeft(2, '0');
    final ss = (elapsed.inSeconds % 60).toString().padLeft(2, '0');
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: EdgeInsets.fromLTRB(
            widget.desktop ? 34 : 16,
            widget.desktop ? 27 : 18,
            widget.desktop ? 34 : 16,
            24,
          ),
          children: [
            Container(
              decoration: BoxDecoration(
                color: _ink,
                borderRadius: BorderRadius.circular(18),
              ),
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: const BoxDecoration(
                          color: Color(0xff4ade80),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 8),
                      const Text(
                        '正在被远程控制',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 20,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                      const Spacer(),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 10, vertical: 4),
                        decoration: BoxDecoration(
                          color: Colors.white.withOpacity(0.12),
                          borderRadius: BorderRadius.circular(99),
                        ),
                        child: Text(
                          '$mm:$ss',
                          style: const TextStyle(
                            color: _lime,
                            fontSize: 12,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    '对方退出远控后将自动关闭此界面。你可以随时点击下方按钮或切换底部选项卡查看其他设置。',
                    style: TextStyle(
                      color: Colors.white70,
                      fontSize: 12.5,
                      height: 1.45,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            for (final client in clients)
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: dark ? const Color(0xff252b27) : Colors.white,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(
                    color:
                        const Color(0xff22c55e).withOpacity(dark ? 0.45 : 0.35),
                  ),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: _ink,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: const Icon(
                        Icons.devices_rounded,
                        color: _lime,
                        size: 22,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            client.name.trim().isEmpty
                                ? client.peerId
                                : client.name.trim(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w700,
                              color: dark ? Colors.white : _ink,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '控制端 ID：${client.peerId}',
                            style: TextStyle(
                              fontSize: 12.5,
                              color: dark ? Colors.white60 : Colors.black54,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xffdc2626),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () =>
                          bind.cmCloseConnection(connId: client.id),
                      icon: const Icon(Icons.link_off_rounded, size: 16),
                      label: const Text('断开'),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 6),
            OutlinedButton.icon(
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(vertical: 13),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
              onPressed: () => setState(() => _controlViewCollapsed = true),
              icon: const Icon(Icons.tune_rounded, size: 18),
              label: const Text('收起到顶部，查看其他选项'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    if (_showingControlledView) {
      return _controlledView(_activeIncomingClients);
    }
    if (_section == _Section.messages && widget.messages != null) {
      return widget.messages!;
    }
    final children = switch (_section) {
      _Section.connect => _connectPage(),
      _Section.devices => _devicesPage(),
      _Section.host => _hostPage(),
      _Section.settings => _preferencesPage(),
      _Section.messages => <Widget>[],
    };
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 960),
        child: ListView(
          key: PageStorageKey(_section),
          padding: EdgeInsets.fromLTRB(widget.desktop ? 34 : 16,
              widget.desktop ? 27 : 16, widget.desktop ? 34 : 16, 24),
          children: children,
        ),
      ),
    );
  }

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Text(text,
            style: TextStyle(
              fontSize: widget.desktop ? 34 : 27,
              fontWeight: FontWeight.w800,
            )),
      );

  List<Widget> _connectPage() => [
        _heading('连接设备'),
        if (!bind.isOutgoingOnly()) ...[
          _localDeviceIdCard(),
          const SizedBox(height: 14),
        ],
        RemoteConnectionCard(
          idController: _remoteId,
          desktop: widget.desktop,
          onConnect: (mode, auth, password) =>
              _connect(null, mode, auth, password),
        ),
        Obx(() {
          if (!gFFI.userModel.isLogin) return const SizedBox.shrink();
          final peers = _mergedAccountPeers();
          final onlineCount = peers.where((p) => p.online).length;
          final offlineCount = peers.length - onlineCount;
          return Padding(
            padding: const EdgeInsets.only(top: 14),
            child: _Surface(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Expanded(child: _SectionTitle('同账户设备（点击直连）')),
                      if (peers.isNotEmpty)
                        _onlineSummaryChip(onlineCount, offlineCount),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (peers.isEmpty)
                    Text(
                      _discovering
                          ? '正在自动同步同账户设备...'
                          : '暂未发现其他同账户设备，新设备登录同一账户后将自动显示。',
                      style: TextStyle(
                        fontSize: 13,
                        color: Theme.of(context)
                            .colorScheme
                            .onSurface
                            .withOpacity(0.6),
                      ),
                    )
                  else
                    Column(
                      children: [for (final peer in peers) _device(peer)],
                    ),
                ],
              ),
            ),
          );
        }),
      ];

  List<Peer> _mergedAccountPeers() {
    final myId = trimID(_serverModel.serverId.text);
    final lanIds = gFFI.lanPeersModel.peers
        .map((p) => p.id.trim())
        .where((id) => id.isNotEmpty)
        .toSet();
    final seen = <String>{};
    final result = <Peer>[];
    for (final peer in [
      ..._directoryAccountPeers,
      ..._discoveredAccountPeers,
      ...gFFI.abModel.currentAbPeers,
    ]) {
      final id = peer.id.trim();
      if (id.isNotEmpty && id != myId && seen.add(id)) {
        if (lanIds.contains(id) && !peer.online) {
          peer.online = true;
        }
        result.add(peer);
      }
    }
    result.sort((a, b) {
      if (a.online != b.online) return a.online ? -1 : 1;
      final nameA = a.alias.isNotEmpty
          ? a.alias
          : (a.hostname.isEmpty ? a.id : a.hostname);
      final nameB = b.alias.isNotEmpty
          ? b.alias
          : (b.hostname.isEmpty ? b.id : b.hostname);
      return nameA.toLowerCase().compareTo(nameB.toLowerCase());
    });
    return result;
  }

  Widget _onlineSummaryChip(int onlineCount, int offlineCount) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: dark ? const Color(0xff262c28) : const Color(0xfff3f2ec),
        borderRadius: BorderRadius.circular(99),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: const BoxDecoration(
              color: Color(0xff22c55e),
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 5),
          Text(
            '在线 $onlineCount',
            style: TextStyle(
              fontSize: 11.5,
              fontWeight: FontWeight.w600,
              color: dark ? const Color(0xff86efac) : const Color(0xff15803d),
            ),
          ),
          if (offlineCount > 0) ...[
            Text(
              ' · ',
              style: TextStyle(
                fontSize: 11.5,
                color: dark ? Colors.white38 : Colors.black38,
              ),
            ),
            Text(
              '离线 $offlineCount',
              style: TextStyle(
                fontSize: 11.5,
                color: dark ? Colors.white54 : Colors.black45,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Peers get _peers => switch (_deviceGroup) {
        _DeviceGroup.account => gFFI.abModel.peersModel,
        _DeviceGroup.recent => gFFI.recentPeersModel,
        _DeviceGroup.favorites => gFFI.favoritePeersModel,
        _DeviceGroup.nearby => gFFI.lanPeersModel,
      };

  Future<void> _loadDeviceGroup({bool scan = false}) async {
    switch (_deviceGroup) {
      case _DeviceGroup.account:
        if (gFFI.userModel.isLogin) {
          await _refreshDiscoveredAccountPeers(scan: true);
        }
      case _DeviceGroup.recent:
        await bind.mainLoadRecentPeers();
      case _DeviceGroup.favorites:
        await bind.mainLoadFavPeers();
      case _DeviceGroup.nearby:
        if (scan) {
          setState(() => _discovering = true);
          try {
            await bind.mainDiscover();
          } finally {
            if (mounted) setState(() => _discovering = false);
          }
        }
        await bind.mainLoadLanPeers();
    }
  }

  List<Widget> _devicesPage() => [
        _heading('设备'),
        _Surface(
            child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(spacing: 8, runSpacing: 4, children: [
              for (final entry in const {
                _DeviceGroup.account: '我的设备',
                _DeviceGroup.recent: '最近连接',
                _DeviceGroup.favorites: '收藏',
                _DeviceGroup.nearby: '局域网',
              }.entries)
                ChoiceChip(
                  label: Text(entry.value),
                  selected: _deviceGroup == entry.key,
                  onSelected: (_) {
                    setState(() => _deviceGroup = entry.key);
                    _loadDeviceGroup(scan: entry.key == _DeviceGroup.nearby);
                  },
                ),
            ]),
            const SizedBox(height: 12),
            TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              decoration: const InputDecoration(
                hintText: '搜索名称或 ID',
                prefixIcon: Icon(Icons.search),
                border: OutlineInputBorder(),
              ),
            ),
            const SizedBox(height: 8),
            if (_deviceGroup == _DeviceGroup.account)
              Obx(() {
                if (!gFFI.userModel.isLogin) {
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.account_circle_outlined),
                    title: const Text('登录后查看同账户设备'),
                    trailing: FilledButton(
                      onPressed: _openAccountLogin,
                      child: const Text('登录'),
                    ),
                  );
                }
                final query = _search.text.trim().toLowerCase();
                final peers = _mergedAccountPeers().where((p) =>
                    p.id.isNotEmpty &&
                    [p.id, p.hostname, p.alias, p.username]
                        .any((value) => value.toLowerCase().contains(query)));
                if (peers.isEmpty) {
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 22),
                    child: Text(
                        _discovering ? '正在自动发现同账户设备...' : '当前账户下暂未发现其他在线设备'),
                  );
                }
                return Column(
                    children: [for (final peer in peers) _device(peer)]);
              })
            else
              ListenableBuilder(
                listenable: _peers,
                builder: (context, _) {
                  final query = _search.text.trim().toLowerCase();
                  final onlineIds = <String>{
                    for (final p in _directoryAccountPeers)
                      if (p.online && p.id.trim().isNotEmpty) p.id.trim(),
                    for (final p in gFFI.lanPeersModel.peers)
                      if (p.id.trim().isNotEmpty) p.id.trim(),
                  };
                  final peers = _peers.peers.where((p) =>
                      p.id.isNotEmpty &&
                      [p.id, p.hostname, p.alias, p.username]
                          .any((value) => value.toLowerCase().contains(query)));
                  if (peers.isEmpty) {
                    return Padding(
                      padding: const EdgeInsets.symmetric(vertical: 22),
                      child: Text(_discovering ? '正在搜索局域网设备' : '没有匹配的设备'),
                    );
                  }
                  return Column(children: [
                    for (final peer in peers)
                      _device(peer..online = peer.online || onlineIds.contains(peer.id.trim())),
                  ]);
                },
              )
          ],
        ))
      ];

  Widget _device(Peer peer) {
    final kind = classifyRemoteDevice(peer.platform);
    final kindLabel = remoteDeviceKindLabel(kind);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final online = peer.online;
    final displayName = peer.alias.isNotEmpty
        ? peer.alias
        : (peer.hostname.isEmpty ? peer.id : peer.hostname);
    final cardBg = online
        ? (dark ? const Color(0xff232a25) : const Color(0xfffafbf7))
        : (dark ? const Color(0xff1e211f) : const Color(0xfff4f3ef));
    final borderColor = online
        ? (dark
            ? const Color(0xff22c55e).withOpacity(0.35)
            : const Color(0xff22c55e).withOpacity(0.28))
        : (dark ? Colors.white10 : Colors.black.withOpacity(0.06));
    final iconBg = online
        ? (dark ? const Color(0xff2b382f) : _ink)
        : (dark ? const Color(0xff2a2e2b) : const Color(0xffe5e4de));
    final iconFg = online
        ? _lime
        : (dark ? Colors.white38 : Colors.black38);
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        color: cardBg,
        borderRadius: BorderRadius.circular(13),
        border: Border.all(color: borderColor),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(13),
        child: InkWell(
          borderRadius: BorderRadius.circular(13),
          onTap: () => _connect(peer.id, RemoteConnectionMode.desktop),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
            child: Row(
              children: [
                Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: iconBg,
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        kind == RemoteDeviceKind.mobile
                            ? Icons.phone_android_rounded
                            : Icons.desktop_windows_rounded,
                        color: iconFg,
                        size: 20,
                      ),
                    ),
                    Positioned(
                      right: -2,
                      bottom: -2,
                      child: Container(
                        width: 12,
                        height: 12,
                        decoration: BoxDecoration(
                          color: online
                              ? const Color(0xff22c55e)
                              : const Color(0xff9ca3af),
                          shape: BoxShape.circle,
                          border: Border.all(color: cardBg, width: 2),
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w700,
                          color: online
                              ? (dark ? Colors.white : _ink)
                              : (dark ? Colors.white54 : Colors.black45),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '${peer.id} · $kindLabel',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: online
                              ? (dark ? Colors.white60 : Colors.black54)
                              : (dark ? Colors.white38 : Colors.black38),
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (online &&
                    kind != RemoteDeviceKind.mobile &&
                    gFFI.userModel.isLogin) ...[
                  IconButton(
                    tooltip: '智能盯屏看守',
                    icon: const Icon(
                      Icons.radar_rounded,
                      size: 19,
                      color: Color(0xff22c55e),
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: () => showWatchdogSheet(
                      context,
                      deviceId: peer.id,
                      deviceName: displayName,
                    ),
                  ),
                  PopupMenuButton<String>(
                    tooltip: '远程重启 / 关机',
                    icon: const Icon(
                      Icons.power_settings_new_rounded,
                      size: 19,
                      color: Color(0xfff59e0b),
                    ),
                    padding: EdgeInsets.zero,
                    onSelected: (action) async {
                      if (action == 'restart') {
                        await _powerControlPeer(peer, shutdown: false);
                      } else if (action == 'shutdown') {
                        await _powerControlPeer(peer, shutdown: true);
                      }
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(
                        value: 'restart',
                        child: Row(
                          children: [
                            Icon(Icons.restart_alt_rounded,
                                size: 18, color: Colors.orange),
                            SizedBox(width: 8),
                            Text('重启设备'),
                          ],
                        ),
                      ),
                      PopupMenuItem(
                        value: 'shutdown',
                        child: Row(
                          children: [
                            Icon(Icons.power_settings_new_rounded,
                                size: 18, color: Colors.redAccent),
                            SizedBox(width: 8),
                            Text('关机',
                                style: TextStyle(color: Colors.redAccent)),
                          ],
                        ),
                      ),
                    ],
                  ),
                ],
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                    color: online
                        ? (dark
                            ? const Color(0xff14532d)
                            : const Color(0xffdcfce7))
                        : (dark
                            ? const Color(0xff2b2f2c)
                            : const Color(0xffe9e8e2)),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 6,
                        height: 6,
                        decoration: BoxDecoration(
                          color: online
                              ? const Color(0xff22c55e)
                              : const Color(0xff9ca3af),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        online ? '在线' : '离线',
                        style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w600,
                          color: online
                              ? (dark
                                  ? const Color(0xff86efac)
                                  : const Color(0xff15803d))
                              : (dark ? Colors.white54 : Colors.black45),
                        ),
                      ),
                    ],
                  ),
                ),
                PopupMenuButton<String>(
                  icon: Icon(
                    Icons.more_vert_rounded,
                    size: 19,
                    color: dark ? Colors.white54 : Colors.black45,
                  ),
                  onSelected: (action) async {
                    if (action == 'restart') {
                      await _powerControlPeer(peer, shutdown: false);
                    } else if (action == 'shutdown') {
                      await _powerControlPeer(peer, shutdown: true);
                    } else if (action == 'favorite') {
                      final favorites = (await bind.mainGetFav()).toSet();
                      if (!favorites.remove(peer.id)) favorites.add(peer.id);
                      await bind.mainStoreFav(favs: favorites.toList());
                      await bind.mainLoadFavPeers();
                    } else if (action == 'rename') {
                      await _rename(peer);
                    } else if (action == 'delete') {
                      await _deletePeer(peer);
                    }
                  },
                  itemBuilder: (_) {
                    final canPowerControl = online &&
                        kind != RemoteDeviceKind.mobile &&
                        gFFI.userModel.isLogin;
                    return <PopupMenuEntry<String>>[
                      if (canPowerControl) ...[
                        const PopupMenuItem(
                          value: 'restart',
                          child: Row(
                            children: [
                              Icon(Icons.restart_alt_rounded,
                                  size: 18, color: Colors.orange),
                              SizedBox(width: 8),
                              Text('重启设备'),
                            ],
                          ),
                        ),
                        const PopupMenuItem(
                          value: 'shutdown',
                          child: Row(
                            children: [
                              Icon(Icons.power_settings_new_rounded,
                                  size: 18, color: Colors.redAccent),
                              SizedBox(width: 8),
                              Text('关机',
                                  style: TextStyle(color: Colors.redAccent)),
                            ],
                          ),
                        ),
                        const PopupMenuDivider(),
                      ],
                      const PopupMenuItem(
                          value: 'favorite', child: Text('切换收藏')),
                      const PopupMenuItem(value: 'rename', child: Text('重命名')),
                      const PopupMenuItem(
                        value: 'delete',
                        child: Text('删除设备',
                            style: TextStyle(color: Colors.redAccent)),
                      ),
                    ];
                  },
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _powerControlPeer(Peer peer, {required bool shutdown}) async {
    final displayName = peer.alias.isNotEmpty
        ? peer.alias
        : (peer.hostname.isEmpty ? peer.id : peer.hostname);
    final actionLabel = shutdown ? '关机' : '重启';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(shutdown ? '关闭远程设备' : '重启远程设备'),
        content: Text(
          shutdown
              ? '确认远程关闭「$displayName (${peer.id})」？\n关机后该设备将离线，需手动开机或网络唤醒后才能再次连接。'
              : '确认远程重启「$displayName (${peer.id})」？\n未保存的工作可能会丢失，设备重启完成后将自动重新上线。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: shutdown ? Colors.redAccent : Colors.orange,
            ),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text('确认$actionLabel'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    final myId = (await bind.mainGetMyId()).trim();
    final res = await RemotePlayDirectoryClient.sendPowerCommand(
      token: token,
      deviceId: peer.id.trim(),
      action: shutdown ? 'shutdown' : 'restart',
      myDeviceId: myId,
    );
    if (!mounted) return;
    if (res.ok) {
      showToast('已向「$displayName」发送$actionLabel指令，设备将在数秒内$actionLabel');
      Future.delayed(const Duration(seconds: 6), () {
        if (mounted) unawaited(_refreshDiscoveredAccountPeers());
      });
    } else {
      showToast(res.error.isNotEmpty ? res.error : '发送$actionLabel指令失败');
    }
  }

  Future<void> _rename(Peer peer) async {
    final value = await _prompt('重命名', '设备名称', initial: peer.alias);
    if (value == null) return;
    await bind.mainSetPeerAlias(id: peer.id, alias: value);
    _loadDeviceGroup();
  }

  Future<void> _deletePeer(Peer peer) async {
    final displayName = peer.alias.isNotEmpty
        ? peer.alias
        : (peer.hostname.isEmpty ? peer.id : peer.hostname);
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除设备'),
        content: Text('确认删除设备「$displayName (${peer.id})」？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.redAccent),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    final targetId = peer.id.trim();
    // 1. Delete from remote directory server if logged in
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    if (token.isNotEmpty) {
      final myId = (await bind.mainGetMyId()).trim();
      final updated = await RemotePlayDirectoryClient.deleteDevice(
        token: token,
        deviceId: targetId,
        myDeviceId: myId,
      );
      if (mounted) {
        setState(() {
          if (updated != null) {
            _directoryAccountPeers = updated;
          } else {
            _directoryAccountPeers = _directoryAccountPeers
                .where((p) => p.id.trim() != targetId)
                .toList();
          }
        });
      }
    } else if (mounted) {
      setState(() {
        _directoryAccountPeers = _directoryAccountPeers
            .where((p) => p.id.trim() != targetId)
            .toList();
      });
    }

    // 2. Delete from local same-account peer cache
    final account = gFFI.userModel.userName.value.trim().toLowerCase();
    if (account.isNotEmpty) {
      final cacheKey = '$kAccountPeersPrefix$account';
      final raw = bind.mainGetLocalOption(key: cacheKey).trim();
      if (raw.isNotEmpty) {
        try {
          final filtered = (jsonDecode(raw) as List<dynamic>)
              .where((item) =>
                  item is Map &&
                  (item['id']?.toString().trim() ?? '') != targetId)
              .toList();
          await bind.mainSetLocalOption(
            key: cacheKey,
            value: jsonEncode(filtered),
          );
        } catch (_) {}
      }
      if (mounted) {
        setState(() {
          _discoveredAccountPeers = _discoveredAccountPeers
              .where((p) => p.id.trim() != targetId)
              .toList();
        });
      }
    }

    // 3. Delete from local recent / favorites / LAN lists
    try {
      await bind.mainRemovePeer(id: targetId);
    } catch (_) {}
    try {
      await bind.mainRemoveDiscovered(id: targetId);
    } catch (_) {}
    try {
      final favorites = (await bind.mainGetFav()).toSet();
      if (favorites.remove(targetId)) {
        await bind.mainStoreFav(favs: favorites.toList());
        await bind.mainLoadFavPeers();
      }
    } catch (_) {}
    try {
      await bind.mainLoadRecentPeers();
      await bind.mainLoadLanPeers();
    } catch (_) {}
    _loadDeviceGroup();
    showToast('已删除设备');
  }

  List<Widget> _hostPage() => [
        _heading('共享此设备'),
        _localDeviceIdCard(),
        const SizedBox(height: 14),
        ListenableBuilder(
          listenable: _serverModel,
          builder: (context, _) {
            final isRunning = widget.desktop
                ? _options[kOptionStopService] != 'Y'
                : _serverModel.isStart;
            return _Surface(
                child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '本机设备：${widget.desktop ? '电脑' : '手机'}',
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
                const SizedBox(height: 8),
                Obx(() {
                  final signedIn = gFFI.userModel.isLogin;
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(signedIn
                        ? Icons.verified_user_outlined
                        : Icons.lock_person_outlined),
                    title: Text(signedIn
                        ? '已绑定账户：${gFFI.userModel.accountLabelWithHandle}'
                        : '未登录账户'),
                    subtitle: Text(
                        signedIn ? '同账户设备可直接免确认远控本机。' : '登录后仅允许同一账户设备免确认远控本机。'),
                    trailing: signedIn
                        ? null
                        : FilledButton(
                            onPressed: _openAccountLogin,
                            child: const Text('登录'),
                          ),
                  );
                }),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  OutlinedButton.icon(
                    icon: Icon(isRunning ? Icons.pause : Icons.play_arrow),
                    label: Text(isRunning ? '暂停共享' : '启动共享'),
                    onPressed: () async {
                      if (widget.desktop) {
                        await bind.mainSetOption(
                            key: kOptionStopService,
                            value: isRunning ? 'Y' : '');
                        await _loadOptions();
                      } else {
                        await _serverModel.toggleService();
                      }
                    },
                  ),
                ]),
                for (final client in _serverModel.clients.where(
                    (client) => !client.disconnected && !client.authorized))
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: RemotePlayConsentCard(
                      client: client,
                      onAccept: () => checkClickTime(client.id,
                          () => _serverModel.sendLoginResponse(client, true)),
                      onReject: () => checkClickTime(client.id,
                          () => _serverModel.sendLoginResponse(client, false)),
                    ),
                  ),
                for (final client in _serverModel.clients.where(
                    (client) => !client.disconnected && client.authorized))
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.devices_outlined),
                    title:
                        Text(client.name.isEmpty ? client.peerId : client.name),
                    subtitle: const Text('已连接'),
                    trailing: Wrap(children: [
                      if (widget.messages != null && !client.isFileTransfer)
                        IconButton(
                          tooltip: '发送消息',
                          icon: const Icon(Icons.chat_bubble_outline),
                          onPressed: () {
                            gFFI.chatModel.changeCurrentKey(
                                MessageKey(client.peerId, client.id));
                            openMessages();
                          },
                        ),
                      TextButton(
                        onPressed: () =>
                            bind.cmCloseConnection(connId: client.id),
                        child: const Text('断开'),
                      ),
                    ]),
                  ),
              ],
            ));
          },
        ),
        const SizedBox(height: 14),
        _customPasswordSurface(),
      ];

  Widget _localDeviceIdCard() => ListenableBuilder(
        listenable: _serverModel.serverId,
        builder: (context, _) {
          final id = trimID(_serverModel.serverId.text);
          final hash =
              (_options[kOptionRemotePlayCustomPassword] as String? ?? '')
                  .trim();
          final expires =
              (_options[kOptionRemotePlayCustomPasswordExpires] as String? ??
                      '')
                  .trim();
          final hasActivePassword =
              hash.isNotEmpty && !isCredentialExpired(expires);
          return LocalDeviceIdCard(
            id: id,
            expiry: _deviceIdExpiryStatus(id),
            saving: _savingDeviceId,
            hasCustomPassword: hasActivePassword,
            onCopy: () => _copy(id),
            onEdit: () => _editDeviceId(id),
            onConfigurePassword: _configureCustomPassword,
          );
        },
      );

  String _deviceIdExpiryStatus(String id) {
    final setting =
        (_options[kOptionRemotePlayDeviceIdLease] as String? ?? '').split(':');
    return setting.length == 2 && setting.first == id
        ? formatExpiryStatus(setting.last)
        : '永久有效';
  }

  Future<void> _editDeviceId(String current) async {
    final id =
        TextEditingController(text: isValidDeviceId(current) ? current : '');
    final minutes = TextEditingController(text: '60');
    var permanent = true;
    final setting =
        (_options[kOptionRemotePlayDeviceIdLease] as String? ?? '').split(':');
    if (setting.length == 2 && setting.first == current) {
      final expiry = int.tryParse(setting.last) ?? 0;
      permanent = expiry == 0;
      if (!permanent) {
        final left = expiry - DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (left > 0) minutes.text = ((left + 59) ~/ 60).toString();
      }
    }
    String? error;
    final navigator = Navigator.of(context, rootNavigator: true);
    final route = DialogRoute<String>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('设备 ID 与有效期'),
          scrollable: true,
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            TextField(
              controller: id,
              keyboardType: TextInputType.number,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(8)
              ],
              decoration: const InputDecoration(labelText: '8 位数字设备 ID'),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('永久有效'),
              value: permanent,
              onChanged: (value) => setDialogState(() => permanent = value),
            ),
            if (!permanent)
              TextField(
                controller: minutes,
                keyboardType: TextInputType.number,
                inputFormatters: [
                  FilteringTextInputFormatter.digitsOnly,
                  LengthLimitingTextInputFormatter(8)
                ],
                decoration: const InputDecoration(labelText: '从现在起有效的分钟数'),
              ),
            if (error != null)
              Text(error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消')),
            FilledButton(
              onPressed: () {
                final duration = int.tryParse(minutes.text) ?? 0;
                if (!isValidDeviceId(id.text) ||
                    (!permanent && duration <= 0)) {
                  setDialogState(() => error = '请输入 8 位数字 ID，限时有效期需大于 0 分钟。');
                  return;
                }
                final expiry = permanent
                    ? 0
                    : (DateTime.now().millisecondsSinceEpoch ~/ 1000) +
                        duration * 60;
                Navigator.pop(context, '${id.text}:$expiry');
              },
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final value = await navigator.push(route);
    await route.completed;
    id.dispose();
    minutes.dispose();
    if (value == null || !mounted) return;
    setState(() => _savingDeviceId = true);
    try {
      await bind.mainChangeId(newId: value);
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (mounted && DateTime.now().isBefore(deadline)) {
        final status = await bind.mainGetAsyncStatus();
        if (status == ' ') {
          await Future<void>.delayed(const Duration(milliseconds: 250));
          continue;
        }
        if (status.isNotEmpty) {
          showToast(translate(status));
          return;
        }
        final previousId = current;
        await _serverModel.fetchID();
        await _loadOptions();
        if (!mounted) return;
        setState(() => _options[kOptionRemotePlayDeviceIdLease] = value);
        if (previousId != value.split(':').first && previousId.isNotEmpty) {
          await _removePreviousDirectoryId(previousId);
        }
        showToast('设备 ID 已更新');
        return;
      }
      if (mounted) showToast('设备 ID 更新超时');
    } catch (_) {
      if (mounted) showToast('无法更新设备 ID');
    } finally {
      if (mounted) {
        setState(() => _savingDeviceId = false);
        unawaited(_syncDirectoryPeers());
      }
    }
  }

  Future<void> _removePreviousDirectoryId(String id) async {
    final token =
        bind.mainGetLocalOption(key: kOptionRemotePlayDirectoryToken).trim();
    if (token.isEmpty) return;
    final current = (await bind.mainGetMyId()).trim();
    if (current != id) {
      await RemotePlayDirectoryClient.deleteDevice(
          token: token, deviceId: id, myDeviceId: current);
    }
  }

  Widget _customPasswordSurface() {
    final hash =
        (_options[kOptionRemotePlayCustomPassword] as String? ?? '').trim();
    final expires =
        (_options[kOptionRemotePlayCustomPasswordExpires] as String? ?? '')
            .trim();
    final hasPassword = hash.isNotEmpty;
    final expired = hasPassword && isCredentialExpired(expires);
    final statusText = !hasPassword ? '未设置' : formatExpiryStatus(expires);
    return _Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(child: _SectionTitle('自定义密码')),
              Chip(
                label: Text(statusText),
                backgroundColor: expired
                    ? Theme.of(context).colorScheme.errorContainer
                    : null,
              ),
            ],
          ),
          Text(hasPassword
              ? (expired
                  ? '当前访问密码已过期，请重新设置。'
                  : '已启用访问密码，使用远程码输入正确密码可免本机同意直接连接。')
              : '设置访问密码及有效期，对方用远程码输入正确密码后无需手动同意即可直连。'),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                icon: const Icon(Icons.key_outlined, size: 17),
                label: Text(hasPassword ? '修改密码与有效期' : '设置密码与有效期'),
                onPressed: () => _configureCustomPassword(),
              ),
              if (hasPassword)
                TextButton(
                  onPressed: () async {
                    await bind.mainSetOption(
                        key: kOptionRemotePlayCustomPassword, value: '');
                    await bind.mainSetOption(
                        key: kOptionRemotePlayCustomPasswordExpires, value: '');
                    await _loadOptions();
                    unawaited(_syncDeviceConfigToCloud());
                    showToast('已清除自定义密码');
                  },
                  child: const Text('清除'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _configureCustomPassword() async {
    final controller = TextEditingController();
    var preset = ExpiryPreset.hour24;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('设置自定义密码与有效期'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: controller,
                obscureText: true,
                autofocus: true,
                decoration: InputDecoration(
                  labelText: '自定义密码',
                  border: const OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 14),
              const Text('有效期', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final item in ExpiryPreset.values)
                    ChoiceChip(
                      label: Text(item.label),
                      selected: preset == item,
                      onSelected: (_) => setDialogState(() => preset = item),
                    ),
                ],
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    final value = controller.text.trim();
    controller.dispose();
    if (confirmed != true) return;
    if (value.isEmpty) {
      showToast('自定义密码不能为空');
      return;
    }
    final exp = computeExpiryTimestamp(preset);
    await bind.mainSetOption(
        key: kOptionRemotePlayCustomPassword, value: value);
    await bind.mainSetOption(
        key: kOptionRemotePlayCustomPasswordExpires, value: exp.toString());
    await _loadOptions();
    unawaited(_syncDeviceConfigToCloud());
    showToast('自定义密码已更新');
  }

  void _copy(String value) {
    Clipboard.setData(ClipboardData(text: value));
    showToast('已复制');
  }

  Future<String?> _prompt(
    String title,
    String label, {
    String initial = '',
    bool obscure = false,
  }) async {
    var value = initial;
    return showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(title),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          obscureText: obscure,
          decoration: InputDecoration(labelText: label),
          onChanged: (text) => value = text,
          onFieldSubmitted: (_) => Navigator.pop(context, value.trim()),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(context), child: const Text('取消')),
          FilledButton(
              onPressed: () => Navigator.pop(context, value.trim()),
              child: const Text('保存')),
        ],
      ),
    );
  }

  List<Widget> _preferencesPage() => [
        _heading('设置'),
        if (!bind.isOutgoingOnly()) ...[
          _localDeviceIdCard(),
          const SizedBox(height: 14),
        ],
        _Surface(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
              const _SectionTitle('账户'),
              Obx(() {
                final signedIn = gFFI.userModel.isLogin;
                return ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(signedIn
                      ? Icons.account_circle
                      : Icons.account_circle_outlined),
                  title: Text(signedIn
                      ? gFFI.userModel.accountLabelWithHandle
                      : '未登录账户'),
                  subtitle: Text(signedIn
                      ? '同账户设备可直接免确认远控，无需密码或本机弹窗。'
                      : '登录自建服务器账户后即可免确认远控同账户设备。'),
                  trailing: signedIn
                      ? OutlinedButton(
                          onPressed: () async {
                            await gFFI.userModel.logOut();
                            if (mounted) setState(() {});
                          },
                          child: const Text('退出登录'),
                        )
                      : FilledButton(
                          onPressed: _openAccountLogin,
                          child: const Text('登录账户'),
                        ),
                );
              }),
            ])),
        if (!bind.isOutgoingOnly()) ...[
          const SizedBox(height: 14),
          _Surface(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                const _SectionTitle('访问权限'),
                for (final permission in const {
                  kOptionEnableKeyboard: '键盘和鼠标',
                  kOptionEnableClipboard: '剪贴板',
                  kOptionEnableAudio: '远程声音',
                }.entries)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(permission.value),
                    value: option2bool(permission.key,
                        _options[permission.key] as String? ?? ''),
                    onChanged: (value) async {
                      await mainSetBoolOption(permission.key, value);
                      await _loadOptions();
                    },
                  ),
                if (widget.desktop)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('剪贴板文件复制粘贴（被控端复制 → 主控端粘贴）'),
                    subtitle: const Text('在被控端复制文件后可直接粘贴到主控端'),
                    value: bind.mainGetUserDefaultOption(
                            key: kOptionEnableFileCopyPaste) !=
                        'N',
                    onChanged: (value) async {
                      await bind.mainSetUserDefaultOption(
                        key: kOptionEnableFileCopyPaste,
                        value: value ? 'Y' : 'N',
                      );
                      if (mounted) setState(() {});
                    },
                  ),
              ]))
        ],
        if (widget.desktop && Platform.isWindows) ...[
          const SizedBox(height: 14),
          _Surface(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                const _SectionTitle('常规与启动'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('开机自启动'),
                  subtitle: Text(bind.mainIsInstalled()
                      ? '随 Windows 开机自动启动后台服务与系统托盘，随时可远程连接'
                      : '登录系统时自动启动托盘图标（建议安装到电脑后启用）'),
                  value: _autoStartEnabled,
                  onChanged: _savingAutoStart ? null : _setAutoStart,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('点击关闭按钮时'),
                  subtitle: const Text('可随时恢复每次询问，或固定最小化到系统托盘 / 直接退出'),
                  trailing: DropdownButton<String>(
                    value: const ['', 'tray', 'exit'].contains(
                            bind.mainGetLocalOption(key: _kCloseActionKey).trim())
                        ? bind.mainGetLocalOption(key: _kCloseActionKey).trim()
                        : '',
                    items: const [
                      DropdownMenuItem(value: '', child: Text('每次询问')),
                      DropdownMenuItem(value: 'tray', child: Text('最小化到系统托盘')),
                      DropdownMenuItem(value: 'exit', child: Text('退出主程序')),
                    ],
                    onChanged: (value) async {
                      if (value == null) return;
                      await bind.mainSetLocalOption(
                        key: _kCloseActionKey,
                        value: value,
                      );
                      if (mounted) setState(() {});
                    },
                  ),
                ),
              ])),
        ],
        const SizedBox(height: 14),
        _Surface(
            child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
              const _SectionTitle('外观与诊断'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('默认视频编码'),
                subtitle: const Text('自动模式优先使用硬件加速 H.265（HEVC）'),
                trailing: DropdownButton<String>(
                  value: const ['auto', 'h265', 'h264', 'vp9', 'av1'].contains(
                          bind.mainGetUserDefaultOption(
                              key: kOptionCodecPreference))
                      ? bind.mainGetUserDefaultOption(
                          key: kOptionCodecPreference)
                      : 'auto',
                  items: const [
                    DropdownMenuItem(
                        value: 'auto', child: Text('自动（优先 H.265）')),
                    DropdownMenuItem(
                        value: 'h265', child: Text('H.265 (HEVC)')),
                    DropdownMenuItem(value: 'h264', child: Text('H.264')),
                    DropdownMenuItem(value: 'vp9', child: Text('VP9')),
                    DropdownMenuItem(value: 'av1', child: Text('AV1')),
                  ],
                  onChanged: (value) async {
                    if (value == null) return;
                    await bind.mainSetUserDefaultOption(
                        key: kOptionCodecPreference, value: value);
                    unawaited(_syncDeviceConfigToCloud());
                    if (mounted) setState(() {});
                  },
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('默认帧率 (FPS)'),
                subtitle: const Text('远程连接默认帧率上限，连接中也可随时切换'),
                trailing: DropdownButton<String>(
                  value: const [
                    '',
                    '30',
                    '60',
                    '90',
                    '120',
                    '144',
                    '240'
                  ].contains(bind.mainGetUserDefaultOption(key: 'custom-fps'))
                      ? bind.mainGetUserDefaultOption(key: 'custom-fps')
                      : '',
                  items: const [
                    DropdownMenuItem(value: '', child: Text('自动')),
                    DropdownMenuItem(value: '30', child: Text('30 FPS')),
                    DropdownMenuItem(value: '60', child: Text('60 FPS')),
                    DropdownMenuItem(value: '90', child: Text('90 FPS')),
                    DropdownMenuItem(value: '120', child: Text('120 FPS')),
                    DropdownMenuItem(value: '144', child: Text('144 FPS')),
                    DropdownMenuItem(value: '240', child: Text('240 FPS')),
                  ],
                  onChanged: (value) async {
                    if (value == null) return;
                    await bind.mainSetUserDefaultOption(
                        key: 'custom-fps', value: value);
                    unawaited(_syncDeviceConfigToCloud());
                    if (mounted) setState(() {});
                  },
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('公网中继协议'),
                subtitle: const Text('默认 TCP（稳定高速，直连自动走 UDP P2P），可手动切 UDP/QUIC'),
                trailing: DropdownButton<String>(
                  value: bind
                              .mainGetLocalOption(
                                  key: kOptionRemotePlayRelayTransport)
                              .trim()
                              .toLowerCase() ==
                          'udp'
                      ? 'udp'
                      : 'tcp',
                  items: const [
                    DropdownMenuItem(value: 'tcp', child: Text('TCP（推荐）')),
                    DropdownMenuItem(value: 'udp', child: Text('UDP / QUIC')),
                  ],
                  onChanged: (value) async {
                    if (value == null) return;
                    await bind.mainSetLocalOption(
                      key: kOptionRemotePlayRelayTransport,
                      value: value == 'udp' ? 'udp' : '',
                    );
                    if (mounted) setState(() {});
                  },
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('主题'),
                trailing: DropdownButton<ThemeMode>(
                  value: MyTheme.getThemeModePreference(),
                  items: const [
                    DropdownMenuItem(
                        value: ThemeMode.system, child: Text('跟随系统')),
                    DropdownMenuItem(value: ThemeMode.light, child: Text('浅色')),
                    DropdownMenuItem(value: ThemeMode.dark, child: Text('深色')),
                  ],
                  onChanged: (mode) async {
                    if (mode == null) return;
                    await MyTheme.changeDarkMode(mode);
                    if (mounted) setState(() {});
                  },
                ),
              ),
              if (!widget.desktop && !isWeb && isAndroid)
                FutureBuilder<bool>(
                  future:
                      AndroidKeepAlive.instance.isIgnoringBatteryOptimizations(),
                  builder: (_, snap) {
                    final ok = snap.data == true;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('后台保活与电池白名单'),
                      subtitle: Text(
                        ok
                            ? '已加入系统电池白名单，切后台不易被系统冻结断连'
                            : '建议开启「无限制/忽略电池优化」，防止切后台几十秒被系统冻结',
                        style: const TextStyle(fontSize: 12),
                      ),
                      trailing: ok
                          ? const Icon(Icons.verified_rounded,
                              color: Color(0xff22c55e))
                          : TextButton(
                              onPressed: () async {
                                await AndroidKeepAlive.instance
                                    .requestIgnoreBatteryOptimizations();
                                if (mounted) setState(() {});
                              },
                              child: const Text('去开启'),
                            ),
                    );
                  },
                ),
              if (widget.desktop)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('打开运行日志'),
                  trailing: const Icon(Icons.open_in_new),
                  onTap: _openLogs,
                ),
              if (widget.desktop &&
                  !bind.isDisableInstallation() &&
                  (!bind.mainIsInstalled() ||
                      bind.mainIsInstalledLowerVersion()))
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(bind.mainIsInstalled() ? '更新已安装版本' : '安装到电脑'),
                  trailing: const Icon(Icons.install_desktop_outlined),
                  onTap: bind.mainGotoInstall,
                ),
              FutureBuilder<String>(
                future: bind.mainGetVersion(),
                builder: (_, snapshot) => ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text(kProductDisplayName),
                  trailing: Text(snapshot.data ?? ''),
                ),
              ),
            ])),
      ];

  Future<void> _openLogs() async {
    final appData = Platform.environment['APPDATA'];
    if (appData == null) return;
    try {
      final logs = Directory('$appData\\RemotePlay\\log');
      await logs.create(recursive: true);
      await Process.start('explorer.exe', [logs.path]);
    } catch (_) {
      showToast('无法打开日志文件夹');
    }
  }
}

class RemoteConnectionCard extends StatefulWidget {
  const RemoteConnectionCard({
    super.key,
    required this.idController,
    required this.desktop,
    required this.onConnect,
  });

  final TextEditingController idController;
  final bool desktop;
  final void Function(
          RemoteConnectionMode mode, RemoteConnectionAuth auth, String password)
      onConnect;

  @override
  State<RemoteConnectionCard> createState() => _RemoteConnectionCardState();
}

class _RemoteConnectionCardState extends State<RemoteConnectionCard> {
  final _form = GlobalKey<FormState>();
  final _passwordController = TextEditingController();
  var _obscurePassword = true;

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  void _connect() {
    if (!_form.currentState!.validate()) return;
    final pwd = _passwordController.text.trim();
    widget.onConnect(
      RemoteConnectionMode.desktop,
      pwd.isNotEmpty
          ? RemoteConnectionAuth.customPassword
          : RemoteConnectionAuth.deviceId,
      pwd,
    );
  }

  Future<void> _openOptions() async {
    if (!_form.currentState!.validate()) return;
    FocusScope.of(context).unfocus();
    final options =
        await showDialog<(RemoteConnectionMode, RemoteConnectionAuth, String)>(
      context: context,
      builder: (context) => _ConnectionOptionsDialog(
        desktop: widget.desktop,
        initialPassword: _passwordController.text.trim(),
      ),
    );
    if (options != null && mounted) {
      widget.onConnect(options.$1, options.$2, options.$3);
    }
  }

  @override
  Widget build(BuildContext context) {
    return _Surface(
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextFormField(
              controller: widget.idController,
              keyboardType: TextInputType.number,
              textInputAction: TextInputAction.next,
              inputFormatters: [
                FilteringTextInputFormatter.digitsOnly,
                LengthLimitingTextInputFormatter(8),
              ],
              decoration: const InputDecoration(
                labelText: '对方设备 ID',
                hintText: '输入 8 位数字',
                border: OutlineInputBorder(),
              ),
              style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              validator: (value) => isValidDeviceId(trimID(value ?? ''))
                  ? null
                  : '请输入 8 位数字设备 ID',
              onFieldSubmitted: (_) => _connect(),
            ),
            const SizedBox(height: 10),
            TextFormField(
              controller: _passwordController,
              obscureText: _obscurePassword,
              textInputAction: TextInputAction.go,
              decoration: InputDecoration(
                labelText: '访问密码（选填）',
                hintText: '输入正确密码免同意直连，留空需对方同意',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: IconButton(
                  tooltip: _obscurePassword ? '显示密码' : '隐藏密码',
                  onPressed: () =>
                      setState(() => _obscurePassword = !_obscurePassword),
                  icon: Icon(
                    _obscurePassword
                        ? Icons.visibility_outlined
                        : Icons.visibility_off_outlined,
                    size: 19,
                  ),
                ),
              ),
              onFieldSubmitted: (_) => _connect(),
            ),
            const SizedBox(height: 12),
            OverflowBar(
              alignment: MainAxisAlignment.spaceBetween,
              overflowSpacing: 4,
              children: [
                TextButton.icon(
                  onPressed: _openOptions,
                  icon: const Icon(Icons.tune, size: 17),
                  label: const Text('连接选项'),
                ),
                FilledButton.icon(
                  onPressed: _connect,
                  icon: const Icon(Icons.north_east, size: 18),
                  label: const Text('连接'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _ConnectionOptionsDialog extends StatefulWidget {
  const _ConnectionOptionsDialog({
    required this.desktop,
    this.initialPassword = '',
  });

  final bool desktop;
  final String initialPassword;

  @override
  State<_ConnectionOptionsDialog> createState() =>
      _ConnectionOptionsDialogState();
}

class _ConnectionOptionsDialogState extends State<_ConnectionOptionsDialog> {
  final _form = GlobalKey<FormState>();
  var _mode = RemoteConnectionMode.desktop;
  late var _auth = widget.initialPassword.isNotEmpty
      ? RemoteConnectionAuth.customPassword
      : RemoteConnectionAuth.deviceId;
  late var _password = widget.initialPassword;

  void _connect() {
    if (!_form.currentState!.validate()) return;
    Navigator.of(context).pop((_mode, _auth, _password.trim()));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('连接选项'),
      scrollable: true,
      content: SizedBox(
        width: 340,
        child: Form(
          key: _form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              DropdownButtonFormField<RemoteConnectionMode>(
                value: _mode,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '连接类型'),
                items: [
                  for (final mode in RemoteConnectionMode.values)
                    if (widget.desktop || mode != RemoteConnectionMode.tunnel)
                      DropdownMenuItem(value: mode, child: Text(mode.label)),
                ],
                onChanged: (mode) => setState(() => _mode = mode!),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<RemoteConnectionAuth>(
                value: _auth,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '验证方式'),
                items: [
                  for (final auth in RemoteConnectionAuth.values)
                    DropdownMenuItem(value: auth, child: Text(auth.label)),
                ],
                onChanged: (auth) => setState(() {
                  _auth = auth!;
                  if (_auth != RemoteConnectionAuth.customPassword) {
                    _password = '';
                  }
                }),
              ),
              if (_auth == RemoteConnectionAuth.customPassword) ...[
                const SizedBox(height: 12),
                TextFormField(
                  initialValue: _password,
                  obscureText: true,
                  decoration: const InputDecoration(labelText: '对方的访问密码'),
                  onChanged: (password) => _password = password,
                  validator: (value) =>
                      (value ?? '').trim().isEmpty ? '请输入访问密码' : null,
                  onFieldSubmitted: (_) => _connect(),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _connect, child: const Text('连接')),
      ],
    );
  }
}

class LocalDeviceIdCard extends StatelessWidget {
  const LocalDeviceIdCard({
    super.key,
    required this.id,
    required this.expiry,
    required this.saving,
    this.hasCustomPassword = false,
    required this.onCopy,
    required this.onEdit,
    this.onConfigurePassword,
  });

  final String id;
  final String expiry;
  final bool saving;
  final bool hasCustomPassword;
  final VoidCallback onCopy;
  final VoidCallback onEdit;
  final VoidCallback? onConfigurePassword;

  @override
  Widget build(BuildContext context) {
    final hasId = isValidDeviceId(id);
    return _Surface(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('本机设备 ID',
                    style: Theme.of(context).textTheme.labelLarge),
              ),
              if (hasCustomPassword)
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                  decoration: BoxDecoration(
                    color: const Color(0xff22c55e).withOpacity(0.14),
                    borderRadius: BorderRadius.circular(99),
                  ),
                  child: const Text(
                    '密码直连已开启',
                    style: TextStyle(
                      fontSize: 11.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xff15803d),
                    ),
                  ),
                ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: hasId
                    ? SelectableText(
                        id,
                        style: const TextStyle(
                            fontSize: 28, fontWeight: FontWeight.w800),
                      )
                    : const Text('正在读取本机设备 ID…'),
              ),
              if (hasId)
                IconButton(
                  tooltip: '复制设备 ID',
                  onPressed: onCopy,
                  icon: const Icon(Icons.copy_outlined),
                ),
            ],
          ),
          if (hasId) Text(expiry),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.tonalIcon(
                onPressed: saving ? null : onEdit,
                icon: const Icon(Icons.edit_outlined),
                label: Text(saving ? '正在保存' : '修改设备 ID 与有效期'),
              ),
              if (onConfigurePassword != null)
                OutlinedButton.icon(
                  onPressed: onConfigurePassword,
                  icon: const Icon(Icons.key_outlined, size: 18),
                  label: Text(hasCustomPassword ? '修改访问密码' : '设置访问密码'),
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: Text(text,
            style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
      );
}

class _Surface extends StatelessWidget {
  const _Surface({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border.all(color: colors.onSurface.withOpacity(.08)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Padding(padding: const EdgeInsets.all(18), child: child),
    );
  }
}
