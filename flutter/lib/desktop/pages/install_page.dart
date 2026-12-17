import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/desktop/widgets/install_directory_confirmation.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_hbb/models/state_model.dart';
import 'package:get/get.dart';
import 'package:path/path.dart';
import 'package:window_manager/window_manager.dart';

const _ink = MyTheme.workspaceInk;
const _paper = MyTheme.workspacePaper;
const _lime = MyTheme.workspaceLime;
const _accent = MyTheme.accent;

class InstallPage extends StatefulWidget {
  const InstallPage({Key? key}) : super(key: key);

  @override
  State<InstallPage> createState() => _InstallPageState();
}

class _InstallPageState extends State<InstallPage> {
  @override
  Widget build(BuildContext context) {
    return DragToResizeArea(
      resizeEdgeSize: stateGlobal.resizeEdgeSize.value,
      enableResizeEdges: windowManagerEnableResizeEdges,
      child: Scaffold(
        backgroundColor: _paper,
        body: const _ZeroFrameInstallWizard(),
      ),
    );
  }
}

class _ZeroFrameInstallWizard extends StatefulWidget {
  const _ZeroFrameInstallWizard({Key? key}) : super(key: key);

  @override
  State<_ZeroFrameInstallWizard> createState() =>
      _ZeroFrameInstallWizardState();
}

class _ZeroFrameInstallWizardState extends State<_ZeroFrameInstallWizard>
    with WindowListener {
  late final TextEditingController pathController;
  final RxBool startmenu = true.obs;
  final RxBool desktopicon = true.obs;
  final RxBool vdd = true.obs;
  final RxBool autostart = true.obs;
  final RxBool installing = false.obs;
  final RxDouble installProgress = 0.0.obs;
  final RxString installStage = '正在准备安装…'.obs;
  final RxBool btnEnabled = true.obs;
  Timer? _progressTimer;

  _ZeroFrameInstallWizardState() {
    pathController = TextEditingController(text: bind.installInstallPath());
    final installOptions = jsonDecode(bind.installInstallOptions());
    startmenu.value = installOptions['STARTMENUSHORTCUTS'] != '0';
    desktopicon.value = installOptions['DESKTOPSHORTCUTS'] != '0';
  }

  @override
  void initState() {
    windowManager.addListener(this);
    super.initState();
  }

  @override
  void dispose() {
    _progressTimer?.cancel();
    windowManager.removeListener(this);
    pathController.dispose();
    super.dispose();
  }

  @override
  void onWindowClose() {
    gFFI.close();
    super.onWindowClose();
    windowManager.setPreventClose(false);
    windowManager.close();
  }

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        _buildBrandRail(),
        Expanded(child: _buildMainPanel(context)),
      ],
    );
  }

  Widget _buildBrandRail() {
    return Container(
      width: 248,
      color: _ink,
      padding: const EdgeInsets.fromLTRB(22, 24, 22, 20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DragToMoveArea(
            child: Row(
              children: [
                Container(
                  width: 38,
                  height: 38,
                  decoration: BoxDecoration(
                    color: _lime,
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: const Icon(
                    Icons.bolt_rounded,
                    color: _ink,
                    size: 24,
                  ),
                ),
                const SizedBox(width: 12),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: const [
                    Text(
                      kProductDisplayName,
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                      ),
                    ),
                    SizedBox(height: 2),
                    Text(
                      'ZeroFrame Desktop',
                      style: TextStyle(
                        color: Color(0xFF9EAAA2),
                        fontSize: 11.5,
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 30),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            decoration: BoxDecoration(
              color: const Color(0xFF313B35),
              borderRadius: BorderRadius.circular(20),
            ),
            child: const Text(
              'Windows 安装向导',
              style: TextStyle(
                color: _lime,
                fontSize: 11.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 22),
          _railFeature(
            Icons.speed_rounded,
            '高刷零延迟串流',
            'DXGI 硬件直采与低延迟硬件编码，高帧率画面稳定流畅。',
          ),
          const SizedBox(height: 18),
          _railFeature(
            Icons.monitor_rounded,
            '关屏 120Hz 虚拟显示',
            '关闭物理显示器自动切换 120Hz 虚拟屏，重新开屏自动还原桌面。',
          ),
          const SizedBox(height: 18),
          _railFeature(
            Icons.verified_user_outlined,
            '系统级常驻服务',
            '开机自动就绪，支持锁屏界面与 UAC 管理员权限控制。',
          ),
          const Spacer(),
          const Divider(color: Color(0xFF36413B), height: 24),
          Row(
            children: const [
              Icon(Icons.check_circle, color: _lime, size: 14),
              SizedBox(width: 6),
              Text(
                'ZeroFrame v1.3.23 · Windows x64',
                style: TextStyle(
                  color: Color(0xFF9EAAA2),
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _railFeature(IconData icon, String title, String desc) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 28,
          height: 28,
          margin: const EdgeInsets.only(top: 1),
          decoration: BoxDecoration(
            color: const Color(0xFF313B35),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Icon(icon, color: _lime, size: 16),
        ),
        const SizedBox(width: 11),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 3),
              Text(
                desc,
                style: const TextStyle(
                  color: Color(0xFF9EAAA2),
                  fontSize: 11.5,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMainPanel(BuildContext context) {
    return Column(
      children: [
        _buildTopWindowBar(),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(28, 6, 28, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '配置安装选项',
                  style: TextStyle(
                    color: _ink,
                    fontSize: 22,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '只需一步，即可完成主程序、系统服务与高刷虚拟显示驱动部署。',
                  style: TextStyle(
                    color: Color(0xFF5D665F),
                    fontSize: 12.5,
                  ),
                ),
                const SizedBox(height: 18),
                _buildPathCard(),
                const SizedBox(height: 14),
                _buildOptionsCard(),
              ],
            ),
          ),
        ),
        _buildFooterBar(),
      ],
    );
  }

  Widget _buildTopWindowBar() {
    return SizedBox(
      height: 40,
      child: Row(
        children: [
          const Expanded(child: DragToMoveArea(child: SizedBox.expand())),
          IconButton(
            onPressed: windowManager.minimize,
            icon: const Icon(Icons.remove, size: 17, color: Color(0xFF4F5952)),
            tooltip: '最小化',
            splashRadius: 16,
          ),
          IconButton(
            onPressed: windowManager.close,
            icon: const Icon(Icons.close, size: 17, color: Color(0xFF4F5952)),
            tooltip: '关闭',
            splashRadius: 16,
          ),
          const SizedBox(width: 6),
        ],
      ),
    );
  }

  Widget _buildPathCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFDDDCD3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '安装目录',
            style: TextStyle(
              color: _ink,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: pathController,
                  readOnly: true,
                  style: const TextStyle(color: _ink, fontSize: 13),
                  decoration: InputDecoration(
                    filled: true,
                    fillColor: const Color(0xFFF6F5F0),
                    contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12, vertical: 11),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: Color(0xFFDDDCD3)),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(color: Color(0xFFDDDCD3)),
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Obx(
                () => OutlinedButton.icon(
                  onPressed: btnEnabled.value ? _selectInstallPath : null,
                  icon: const Icon(Icons.folder_open_rounded, size: 16),
                  label: const Text('更改'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: _ink,
                    side: const BorderSide(color: Color(0xFFC9C9BE)),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(10),
                    ),
                    padding: const EdgeInsets.symmetric(
                        horizontal: 14, vertical: 12),
                  ),
                ),
              ),
            ],
          ),
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: pathController,
            builder: (context, value, child) =>
                InstallDirectoryWarning(directoryPath: value.text),
          ),
        ],
      ),
    );
  }

  Widget _buildOptionsCard() {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: const Color(0xFFDDDCD3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            '组件与快捷方式',
            style: TextStyle(
              color: _ink,
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 12),
          _buildFeatureToggle(
            value: vdd,
            icon: Icons.display_settings_rounded,
            title: '120Hz 高刷虚拟显示器驱动',
            badge: '推荐',
            subtitle: '关闭物理显示器后自动切入 120Hz 虚拟屏保持满帧无闪屏，开屏自动还原桌面',
          ),
          const Divider(color: Color(0xFFEAE9E2), height: 22),
          Row(
            children: [
              Expanded(
                child: _buildCompactToggle(
                  value: desktopicon,
                  icon: Icons.desktop_windows_outlined,
                  label: '创建桌面快捷方式',
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildCompactToggle(
                  value: startmenu,
                  icon: Icons.apps_rounded,
                  label: '创建开始菜单项',
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          _buildCompactToggle(
            value: autostart,
            icon: Icons.power_settings_new_rounded,
            label: '开机自动启动（后台待机，随时可远控）',
          ),
        ],
      ),
    );
  }

  Widget _buildFeatureToggle({
    required RxBool value,
    required IconData icon,
    required String title,
    required String badge,
    required String subtitle,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: () {
        if (btnEnabled.value) value.value = !value.value;
      },
      child: Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: const Color(0xFFF7F8F2),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: const Color(0xFFE0E4D4)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: BoxDecoration(
                color: _lime.withOpacity(0.55),
                borderRadius: BorderRadius.circular(9),
              ),
              child: Icon(icon, color: _accent, size: 19),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        title,
                        style: const TextStyle(
                          color: _ink,
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 7, vertical: 1.5),
                        decoration: BoxDecoration(
                          color: _lime,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Text(
                          badge,
                          style: const TextStyle(
                            color: _ink,
                            fontSize: 10.5,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    subtitle,
                    style: const TextStyle(
                      color: Color(0xFF5D665F),
                      fontSize: 11.5,
                      height: 1.4,
                    ),
                  ),
                ],
              ),
            ),
            Obx(
              () => Switch(
                value: value.value,
                activeColor: _accent,
                activeTrackColor: _lime,
                onChanged: btnEnabled.value ? (v) => value.value = v : null,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCompactToggle({
    required RxBool value,
    required IconData icon,
    required String label,
  }) {
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: () {
        if (btnEnabled.value) value.value = !value.value;
      },
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 4),
        child: Row(
          children: [
            Obx(
              () => Checkbox(
                visualDensity: const VisualDensity(horizontal: -4, vertical: -4),
                activeColor: _accent,
                shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(4)),
                value: value.value,
                onChanged:
                    btnEnabled.value ? (v) => value.value = v ?? false : null,
              ),
            ),
            const SizedBox(width: 6),
            Icon(icon, size: 16, color: const Color(0xFF5D665F)),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                label,
                style: const TextStyle(color: _ink, fontSize: 12.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildFooterBar() {
    return Container(
      padding: const EdgeInsets.fromLTRB(28, 14, 28, 20),
      decoration: const BoxDecoration(
        color: Colors.white,
        border: Border(top: BorderSide(color: Color(0xFFE3E2DA))),
      ),
      child: Obx(() {
        if (installing.value) {
          final pct = (installProgress.value.clamp(0.0, 1.0) * 100).round();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      installStage.value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: _ink,
                        fontSize: 12.5,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Text(
                    '$pct%',
                    style: const TextStyle(
                      color: _accent,
                      fontSize: 13.5,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              ClipRRect(
                borderRadius: BorderRadius.circular(6),
                child: LinearProgressIndicator(
                  value: installProgress.value.clamp(0.0, 1.0),
                  minHeight: 7,
                  backgroundColor: const Color(0xFFE7E8DF),
                  color: _accent,
                ),
              ),
            ],
          );
        }

        return Row(
          children: [
            if (!bind.installShowRunWithoutInstall())
              TextButton.icon(
                onPressed:
                    btnEnabled.value ? () => bind.installRunWithoutInstall() : null,
                icon: const Icon(Icons.play_circle_outline_rounded, size: 16),
                label: const Text('免安装临时运行'),
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFF5D665F),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
              ),
            const Spacer(),
            OutlinedButton(
              onPressed: btnEnabled.value ? () => windowManager.close() : null,
              style: OutlinedButton.styleFrom(
                foregroundColor: _ink,
                side: const BorderSide(color: Color(0xFFC9C9BE)),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(22),
                ),
                padding:
                    const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              ),
              child: const Text('取消'),
            ),
            const SizedBox(width: 10),
            ElevatedButton.icon(
              onPressed: btnEnabled.value ? _startInstall : null,
              icon: const Icon(Icons.download_done_rounded, size: 18),
              label: const Text(
                '立即安装',
                style: TextStyle(fontWeight: FontWeight.w600, fontSize: 14),
              ),
              style: ElevatedButton.styleFrom(
                backgroundColor: _accent,
                foregroundColor: Colors.white,
                elevation: 0,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(22),
                ),
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              ),
            ),
          ],
        );
      }),
    );
  }

  Future<void> _startInstall() async {
    if (!btnEnabled.value) return;
    final installPath = pathController.text;
    btnEnabled.value = false;
    try {
      final confirmed =
          await confirmInstallDirectory(this.context, targetPath: installPath);
      if (!mounted || !confirmed) return;
      installing.value = true;
      installProgress.value = 0.06;
      installStage.value = '正在清理旧版本服务与进程…';
      _startProgressTicker(installPath);
      String args = '';
      if (startmenu.value) args += ' startmenu';
      if (desktopicon.value) args += ' desktopicon';
      if (vdd.value) args += ' vdd';
      if (!autostart.value) args += ' noautostart';
      await bind.installInstallMe(options: args, path: installPath);
      if (mounted) {
        _progressTimer?.cancel();
        installProgress.value = 1.0;
        installStage.value = '安装完成，正在启动 $kProductDisplayName…';
      }
    } finally {
      if (mounted && !installing.value) btnEnabled.value = true;
    }
  }

  void _startProgressTicker(String installPath) {
    _progressTimer?.cancel();
    final startedAt = DateTime.now();
    _progressTimer = Timer.periodic(const Duration(milliseconds: 180), (_) {
      if (!mounted || !installing.value) {
        _progressTimer?.cancel();
        return;
      }
      final elapsedMs = DateTime.now().difference(startedAt).inMilliseconds;
      final exeCopied = File('$installPath\\ZeroFrame.exe').existsSync() &&
          File('$installPath\\librustdesk.dll').existsSync();
      double target;
      if (elapsedMs < 1500) {
        target = 0.08 + (elapsedMs / 1500.0) * 0.16;
        installStage.value = '正在清理旧版本服务与进程…';
      } else if (elapsedMs < 4000) {
        target = 0.24 + ((elapsedMs - 1500) / 2500.0) * 0.34;
        installStage.value =
            exeCopied ? '正在部署组件与快捷方式…' : '正在复制程序文件…';
      } else if (elapsedMs < 8000) {
        target = 0.58 + ((elapsedMs - 4000) / 4000.0) * 0.30;
        installStage.value = vdd.value
            ? '正在配置系统服务与 120Hz 虚拟屏驱动…'
            : '正在配置系统服务…';
      } else {
        final tail = ((elapsedMs - 8000) / 12000.0).clamp(0.0, 1.0);
        target = 0.88 + tail * 0.10;
        installStage.value = '正在启动 $kProductDisplayName 系统服务…';
      }
      if (target > installProgress.value) {
        installProgress.value = target.clamp(0.0, 0.98);
      }
    });
  }

  Future<void> _selectInstallPath() async {
    final selected = await FilePicker.platform
        .getDirectoryPath(initialDirectory: pathController.text);
    if (selected != null) {
      pathController.text = join(selected, await bind.mainGetAppName());
    }
  }
}
