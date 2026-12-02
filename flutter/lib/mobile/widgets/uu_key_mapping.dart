import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/models/input_model.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

const String _kUuKeymapOptionKey = 'remoteplay-uu-keymap-v1';

class _KeyOption {
  final String code;
  final String label;
  final bool isMouse;
  const _KeyOption(this.code, this.label, {this.isMouse = false});
}

const List<_KeyOption> _kAllBindableKeys = [
  _KeyOption('MOUSE_LEFT', '左键', isMouse: true),
  _KeyOption('MOUSE_RIGHT', '右键', isMouse: true),
  _KeyOption('MOUSE_MIDDLE', '中键', isMouse: true),
  _KeyOption('VK_SPACE', 'Space'),
  _KeyOption('VK_SHIFT', 'Shift'),
  _KeyOption('VK_CONTROL', 'Ctrl'),
  _KeyOption('VK_MENU', 'Alt'),
  _KeyOption('VK_TAB', 'Tab'),
  _KeyOption('VK_ESCAPE', 'Esc'),
  _KeyOption('VK_RETURN', 'Enter'),
  _KeyOption('VK_BACK', '⌫'),
  _KeyOption('VK_Q', 'Q'),
  _KeyOption('VK_W', 'W'),
  _KeyOption('VK_E', 'E'),
  _KeyOption('VK_R', 'R'),
  _KeyOption('VK_T', 'T'),
  _KeyOption('VK_Y', 'Y'),
  _KeyOption('VK_U', 'U'),
  _KeyOption('VK_I', 'I'),
  _KeyOption('VK_O', 'O'),
  _KeyOption('VK_P', 'P'),
  _KeyOption('VK_A', 'A'),
  _KeyOption('VK_S', 'S'),
  _KeyOption('VK_D', 'D'),
  _KeyOption('VK_F', 'F'),
  _KeyOption('VK_G', 'G'),
  _KeyOption('VK_H', 'H'),
  _KeyOption('VK_J', 'J'),
  _KeyOption('VK_K', 'K'),
  _KeyOption('VK_L', 'L'),
  _KeyOption('VK_Z', 'Z'),
  _KeyOption('VK_X', 'X'),
  _KeyOption('VK_C', 'C'),
  _KeyOption('VK_V', 'V'),
  _KeyOption('VK_B', 'B'),
  _KeyOption('VK_N', 'N'),
  _KeyOption('VK_M', 'M'),
  _KeyOption('VK_1', '1'),
  _KeyOption('VK_2', '2'),
  _KeyOption('VK_3', '3'),
  _KeyOption('VK_4', '4'),
  _KeyOption('VK_5', '5'),
  _KeyOption('VK_6', '6'),
  _KeyOption('VK_7', '7'),
  _KeyOption('VK_8', '8'),
  _KeyOption('VK_9', '9'),
  _KeyOption('VK_0', '0'),
  _KeyOption('VK_F1', 'F1'),
  _KeyOption('VK_F2', 'F2'),
  _KeyOption('VK_F3', 'F3'),
  _KeyOption('VK_F4', 'F4'),
  _KeyOption('VK_F5', 'F5'),
  _KeyOption('VK_UP', '↑'),
  _KeyOption('VK_DOWN', '↓'),
  _KeyOption('VK_LEFT', '←'),
  _KeyOption('VK_RIGHT', '→'),
];

class _MappedItem {
  String id;
  String kind; // 'key' | 'wasd'
  String code;
  String label;
  double x; // normalized 0..1
  double y; // normalized 0..1
  double size;

  _MappedItem({
    required this.id,
    required this.kind,
    required this.code,
    required this.label,
    required this.x,
    required this.y,
    required this.size,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'kind': kind,
        'code': code,
        'label': label,
        'x': x,
        'y': y,
        'size': size,
      };

  static _MappedItem fromJson(Map<String, dynamic> json) => _MappedItem(
        id: json['id']?.toString() ?? UniqueKey().toString(),
        kind: json['kind']?.toString() ?? 'key',
        code: json['code']?.toString() ?? 'VK_SPACE',
        label: json['label']?.toString() ?? 'Space',
        x: (json['x'] as num?)?.toDouble() ?? 0.5,
        y: (json['y'] as num?)?.toDouble() ?? 0.5,
        size: (json['size'] as num?)?.toDouble() ?? 52.0,
      );

  _MappedItem copy() => _MappedItem(
        id: id,
        kind: kind,
        code: code,
        label: label,
        x: x,
        y: y,
        size: size,
      );
}

List<_MappedItem> _presetItems(String preset) {
  switch (preset) {
    case 'fps':
      return [
        _MappedItem(id: 'wasd', kind: 'wasd', code: 'WASD', label: 'WASD', x: 0.14, y: 0.72, size: 112),
        _MappedItem(id: 'lmb_l', kind: 'key', code: 'MOUSE_LEFT', label: '开火', x: 0.10, y: 0.28, size: 58),
        _MappedItem(id: 'lmb_r', kind: 'key', code: 'MOUSE_LEFT', label: '左键', x: 0.88, y: 0.68, size: 64),
        _MappedItem(id: 'rmb', kind: 'key', code: 'MOUSE_RIGHT', label: '开镜', x: 0.90, y: 0.42, size: 54),
        _MappedItem(id: 'r', kind: 'key', code: 'VK_R', label: 'R', x: 0.78, y: 0.52, size: 48),
        _MappedItem(id: 'space', kind: 'key', code: 'VK_SPACE', label: '跳', x: 0.91, y: 0.85, size: 52),
        _MappedItem(id: 'c', kind: 'key', code: 'VK_C', label: '蹲', x: 0.78, y: 0.85, size: 48),
        _MappedItem(id: 'shift', kind: 'key', code: 'VK_SHIFT', label: '跑', x: 0.25, y: 0.46, size: 46),
        _MappedItem(id: 'f', kind: 'key', code: 'VK_F', label: 'F', x: 0.69, y: 0.65, size: 46),
        _MappedItem(id: 'g', kind: 'key', code: 'VK_G', label: 'G', x: 0.78, y: 0.34, size: 44),
        _MappedItem(id: 'k1', kind: 'key', code: 'VK_1', label: '1', x: 0.40, y: 0.88, size: 42),
        _MappedItem(id: 'k2', kind: 'key', code: 'VK_2', label: '2', x: 0.48, y: 0.88, size: 42),
        _MappedItem(id: 'k3', kind: 'key', code: 'VK_3', label: '3', x: 0.56, y: 0.88, size: 42),
        _MappedItem(id: 'esc', kind: 'key', code: 'VK_ESCAPE', label: 'Esc', x: 0.08, y: 0.14, size: 40),
      ];
    case 'moba':
      return [
        _MappedItem(id: 'wasd', kind: 'wasd', code: 'WASD', label: 'WASD', x: 0.14, y: 0.74, size: 112),
        _MappedItem(id: 'lmb', kind: 'key', code: 'MOUSE_LEFT', label: '左键', x: 0.89, y: 0.78, size: 62),
        _MappedItem(id: 'rmb', kind: 'key', code: 'MOUSE_RIGHT', label: '右键', x: 0.77, y: 0.84, size: 52),
        _MappedItem(id: 'q', kind: 'key', code: 'VK_Q', label: 'Q', x: 0.72, y: 0.66, size: 50),
        _MappedItem(id: 'w', kind: 'key', code: 'VK_W', label: 'W', x: 0.78, y: 0.50, size: 50),
        _MappedItem(id: 'e', kind: 'key', code: 'VK_E', label: 'E', x: 0.88, y: 0.42, size: 50),
        _MappedItem(id: 'r', kind: 'key', code: 'VK_R', label: 'R', x: 0.90, y: 0.58, size: 54),
        _MappedItem(id: 'd', kind: 'key', code: 'VK_D', label: 'D', x: 0.64, y: 0.84, size: 44),
        _MappedItem(id: 'f', kind: 'key', code: 'VK_F', label: 'F', x: 0.56, y: 0.84, size: 44),
        _MappedItem(id: 'b', kind: 'key', code: 'VK_B', label: 'B', x: 0.48, y: 0.84, size: 44),
        _MappedItem(id: 'space', kind: 'key', code: 'VK_SPACE', label: 'Space', x: 0.64, y: 0.54, size: 46),
      ];
    case 'custom':
      return [
        _MappedItem(id: 'wasd', kind: 'wasd', code: 'WASD', label: 'WASD', x: 0.14, y: 0.74, size: 112),
        _MappedItem(id: 'lmb', kind: 'key', code: 'MOUSE_LEFT', label: '左键', x: 0.88, y: 0.74, size: 62),
        _MappedItem(id: 'space', kind: 'key', code: 'VK_SPACE', label: 'Space', x: 0.76, y: 0.82, size: 50),
      ];
    case 'action':
    default:
      return [
        _MappedItem(id: 'wasd', kind: 'wasd', code: 'WASD', label: 'WASD', x: 0.14, y: 0.72, size: 114),
        _MappedItem(id: 'lmb', kind: 'key', code: 'MOUSE_LEFT', label: '攻击', x: 0.89, y: 0.74, size: 64),
        _MappedItem(id: 'rmb', kind: 'key', code: 'MOUSE_RIGHT', label: '闪避', x: 0.77, y: 0.84, size: 52),
        _MappedItem(id: 'e', kind: 'key', code: 'VK_E', label: 'E', x: 0.75, y: 0.64, size: 52),
        _MappedItem(id: 'q', kind: 'key', code: 'VK_Q', label: 'Q', x: 0.83, y: 0.48, size: 52),
        _MappedItem(id: 'r', kind: 'key', code: 'VK_R', label: 'R', x: 0.92, y: 0.52, size: 48),
        _MappedItem(id: 'space', kind: 'key', code: 'VK_SPACE', label: '跳', x: 0.91, y: 0.88, size: 48),
        _MappedItem(id: 'shift', kind: 'key', code: 'VK_SHIFT', label: '冲刺', x: 0.66, y: 0.84, size: 46),
        _MappedItem(id: 'f', kind: 'key', code: 'VK_F', label: 'F', x: 0.66, y: 0.64, size: 46),
        _MappedItem(id: 'k1', kind: 'key', code: 'VK_1', label: '1', x: 0.92, y: 0.18, size: 40),
        _MappedItem(id: 'k2', kind: 'key', code: 'VK_2', label: '2', x: 0.92, y: 0.28, size: 40),
        _MappedItem(id: 'k3', kind: 'key', code: 'VK_3', label: '3', x: 0.92, y: 0.38, size: 40),
        _MappedItem(id: 'tab', kind: 'key', code: 'VK_TAB', label: 'Tab', x: 0.08, y: 0.26, size: 42),
        _MappedItem(id: 'esc', kind: 'key', code: 'VK_ESCAPE', label: 'Esc', x: 0.08, y: 0.14, size: 42),
      ];
  }
}

const Map<String, String> _kPresetNames = {
  'action': '动作/RPG',
  'fps': 'FPS/射击',
  'moba': 'MOBA',
  'custom': '自定义',
};

class UuKeyMappingOverlay extends StatefulWidget {
  final FFI ffi;
  final VoidCallback onClose;

  const UuKeyMappingOverlay({
    super.key,
    required this.ffi,
    required this.onClose,
  });

  @override
  State<UuKeyMappingOverlay> createState() => _UuKeyMappingOverlayState();
}

class _UuKeyMappingOverlayState extends State<UuKeyMappingOverlay> {
  static const List<double> _opacityLevels = [0.38, 0.68, 0.92];

  String _preset = 'action';
  Map<String, List<_MappedItem>> _profiles = {};
  bool _editMode = false;
  String? _selectedId;
  int _opacityIdx = 1;
  final Set<String> _pressedIds = <String>{};

  List<_MappedItem> get _items => _profiles[_preset] ?? const [];
  double get _opacity => _opacityLevels[_opacityIdx];

  @override
  void initState() {
    super.initState();
    _loadSaved();
  }

  void _loadSaved() {
    for (final key in _kPresetNames.keys) {
      _profiles[key] = _presetItems(key);
    }
    final raw = bind.mainGetLocalOption(key: _kUuKeymapOptionKey).trim();
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final savedPreset = decoded['preset']?.toString();
        if (savedPreset != null && _kPresetNames.containsKey(savedPreset)) {
          _preset = savedPreset;
        }
        final savedOpacity = decoded['opacityIdx'];
        if (savedOpacity is int &&
            savedOpacity >= 0 &&
            savedOpacity < _opacityLevels.length) {
          _opacityIdx = savedOpacity;
        }
        final profiles = decoded['profiles'];
        if (profiles is Map) {
          for (final entry in profiles.entries) {
            final key = entry.key.toString();
            if (entry.value is List) {
              _profiles[key] = (entry.value as List)
                  .whereType<Map<String, dynamic>>()
                  .map(_MappedItem.fromJson)
                  .toList();
            }
          }
        }
      }
    } catch (_) {}
  }

  void _save() {
    final payload = {
      'preset': _preset,
      'opacityIdx': _opacityIdx,
      'profiles': {
        for (final entry in _profiles.entries)
          entry.key: entry.value.map((e) => e.toJson()).toList(),
      },
    };
    bind.mainSetLocalOption(
      key: _kUuKeymapOptionKey,
      value: jsonEncode(payload),
    );
  }

  void _sendMappedKey(String code, bool down) {
    if (!widget.ffi.ffiModel.keyboard) return;
    if (down) HapticFeedback.selectionClick();
    if (code == 'MOUSE_LEFT') {
      widget.ffi.inputModel.sendMouse(down ? 'down' : 'up', MouseButtons.left);
      return;
    }
    if (code == 'MOUSE_RIGHT') {
      widget.ffi.inputModel.sendMouse(down ? 'down' : 'up', MouseButtons.right);
      return;
    }
    if (code == 'MOUSE_MIDDLE') {
      widget.ffi.inputModel.sendMouse(down ? 'down' : 'up', MouseButtons.wheel);
      return;
    }
    bind.sessionInputKey(
      sessionId: widget.ffi.sessionId,
      name: code,
      down: down,
      press: false,
      alt: false,
      ctrl: false,
      shift: false,
      command: false,
    );
  }

  void _addNewKey() {
    final id = 'k_${DateTime.now().millisecondsSinceEpoch}';
    final item = _MappedItem(
      id: id,
      kind: 'key',
      code: 'VK_F',
      label: 'F',
      x: 0.5,
      y: 0.5,
      size: 50,
    );
    setState(() {
      _profiles[_preset] = [..._items, item];
      _selectedId = id;
    });
    _save();
  }

  void _addWasdStick() {
    if (_items.any((e) => e.kind == 'wasd')) return;
    final item = _MappedItem(
      id: 'wasd_${DateTime.now().millisecondsSinceEpoch}',
      kind: 'wasd',
      code: 'WASD',
      label: 'WASD',
      x: 0.15,
      y: 0.72,
      size: 112,
    );
    setState(() {
      _profiles[_preset] = [..._items, item];
      _selectedId = item.id;
    });
    _save();
  }

  Future<void> _pickKeyBinding(_MappedItem item) async {
    final chosen = await showDialog<_KeyOption>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xF5161C24),
        title: const Text('选择绑定按键', style: TextStyle(color: Colors.white, fontSize: 15)),
        content: SizedBox(
          width: 340,
          height: 280,
          child: SingleChildScrollView(
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              children: _kAllBindableKeys.map((opt) {
                final active = opt.code == item.code;
                return GestureDetector(
                  onTap: () => Navigator.of(ctx).pop(opt),
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                    decoration: BoxDecoration(
                      color: active ? const Color(0xFF2F80ED) : const Color(0x22FFFFFF),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: active ? const Color(0xFF60A5FA) : const Color(0x28FFFFFF),
                      ),
                    ),
                    child: Text(
                      opt.label,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('取消'),
          ),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      item.code = chosen.code;
      item.label = chosen.label;
    });
    _save();
  }

  _MappedItem? get _selectedItem {
    if (_selectedId == null) return null;
    for (final item in _items) {
      if (item.id == _selectedId) return item;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final w = constraints.maxWidth;
        final h = constraints.maxHeight;
        final pad = MediaQuery.of(context).padding;
        final selected = _selectedItem;

        return Material(
          type: MaterialType.transparency,
          child: Stack(
            children: [
              // Mapped items
              for (final item in _items)
                Positioned(
                  left: (item.x * w - item.size / 2).clamp(0.0, math.max(0.0, w - item.size)),
                  top: (item.y * h - item.size / 2).clamp(0.0, math.max(0.0, h - item.size)),
                  child: Opacity(
                    opacity: _editMode ? 0.95 : _opacity,
                    child: _editMode
                        ? _buildEditableItem(item, w, h)
                        : _buildPlayableItem(item),
                  ),
                ),

              // Top compact utility bar
              Positioned(
                top: pad.top + 6,
                left: 0,
                right: 0,
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                    decoration: BoxDecoration(
                      color: const Color(0xC810151C),
                      borderRadius: BorderRadius.circular(18),
                      border: Border.all(color: const Color(0x38FFFFFF), width: 0.8),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final entry in _kPresetNames.entries)
                            Padding(
                              padding: const EdgeInsets.only(right: 4),
                              child: GestureDetector(
                                onTap: () {
                                  setState(() {
                                    _preset = entry.key;
                                    _selectedId = null;
                                  });
                                  _save();
                                },
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                                  decoration: BoxDecoration(
                                    color: _preset == entry.key
                                        ? const Color(0xFF2F80ED)
                                        : const Color(0x22FFFFFF),
                                    borderRadius: BorderRadius.circular(12),
                                  ),
                                  child: Text(
                                    entry.value,
                                    style: TextStyle(
                                      color: _preset == entry.key ? Colors.white : Colors.white70,
                                      fontSize: 11,
                                      fontWeight: _preset == entry.key ? FontWeight.w600 : FontWeight.w400,
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          const SizedBox(width: 2),
                          _barChip(
                            _editMode ? '完成' : '编辑键位',
                            active: _editMode,
                            onTap: () {
                              setState(() {
                                _editMode = !_editMode;
                                if (!_editMode) _selectedId = null;
                              });
                              _save();
                            },
                          ),
                          if (_editMode) ...[
                            const SizedBox(width: 4),
                            _barChip('+ 按键', onTap: _addNewKey),
                            if (!_items.any((e) => e.kind == 'wasd')) ...[
                              const SizedBox(width: 4),
                              _barChip('+ 摇杆', onTap: _addWasdStick),
                            ],
                            const SizedBox(width: 4),
                            _barChip('重置', onTap: () {
                              setState(() {
                                _profiles[_preset] = _presetItems(_preset);
                                _selectedId = null;
                              });
                              _save();
                            }),
                          ],
                          const SizedBox(width: 4),
                          GestureDetector(
                            onTap: () {
                              setState(() => _opacityIdx = (_opacityIdx + 1) % _opacityLevels.length);
                              _save();
                            },
                            child: Container(
                              width: 26,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: const Color(0x28FFFFFF),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(Icons.opacity_rounded, size: 14, color: Colors.white),
                            ),
                          ),
                          const SizedBox(width: 4),
                          GestureDetector(
                            onTap: widget.onClose,
                            child: Container(
                              width: 26,
                              height: 24,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: const Color(0x33FF4D4F),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: const Icon(Icons.close_rounded, size: 15, color: Color(0xFFFF6B6B)),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),

              // Bottom inspector bar when editing a selected key
              if (_editMode && selected != null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: pad.bottom + 8,
                  child: Center(
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                      decoration: BoxDecoration(
                        color: const Color(0xE8121720),
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: const Color(0x4460A5FA)),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '选中: ${selected.label}',
                            style: const TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(width: 10),
                          if (selected.kind == 'key') ...[
                            _barChip('改键', active: true, onTap: () => _pickKeyBinding(selected)),
                            const SizedBox(width: 6),
                          ],
                          _barChip('缩小', onTap: () {
                            setState(() {
                              final minS = selected.kind == 'wasd' ? 84.0 : 34.0;
                              selected.size = math.max(minS, selected.size - 6);
                            });
                            _save();
                          }),
                          const SizedBox(width: 4),
                          _barChip('放大', onTap: () {
                            setState(() {
                              final maxS = selected.kind == 'wasd' ? 150.0 : 86.0;
                              selected.size = math.min(maxS, selected.size + 6);
                            });
                            _save();
                          }),
                          const SizedBox(width: 6),
                          _barChip(
                            '删除',
                            danger: true,
                            onTap: () {
                              setState(() {
                                _profiles[_preset] =
                                    _items.where((e) => e.id != selected.id).toList();
                                _selectedId = null;
                              });
                              _save();
                            },
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }

  Widget _barChip(String text, {bool active = false, bool danger = false, required VoidCallback onTap}) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: danger
              ? const Color(0x44FF4D4F)
              : (active ? const Color(0xFF22C55E) : const Color(0x28FFFFFF)),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          text,
          style: TextStyle(
            color: danger ? const Color(0xFFFF8080) : Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }

  Widget _buildEditableItem(_MappedItem item, double w, double h) {
    final isSelected = _selectedId == item.id;
    return GestureDetector(
      onTap: () => setState(() => _selectedId = item.id),
      onPanStart: (_) => setState(() => _selectedId = item.id),
      onPanUpdate: (d) {
        setState(() {
          item.x = ((item.x * w + d.delta.dx) / w).clamp(0.03, 0.97);
          item.y = ((item.y * h + d.delta.dy) / h).clamp(0.06, 0.94);
        });
      },
      onPanEnd: (_) => _save(),
      child: Container(
        width: item.size,
        height: item.size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: isSelected ? const Color(0xAA2F80ED) : const Color(0x99161D26),
          border: Border.all(
            color: isSelected ? const Color(0xFF93C5FD) : const Color(0x99FFFFFF),
            width: isSelected ? 2.2 : 1.2,
          ),
        ),
        child: Text(
          item.label,
          textAlign: TextAlign.center,
          style: TextStyle(
            color: Colors.white,
            fontSize: item.kind == 'wasd' ? 13 : (item.label.length > 2 ? 11 : 14),
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  Widget _buildPlayableItem(_MappedItem item) {
    if (item.kind == 'wasd') {
      return _WasdStick(
        size: item.size,
        onKeyChange: _sendMappedKey,
      );
    }
    final pressed = _pressedIds.contains(item.id);
    final isMouse = item.code.startsWith('MOUSE_');
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (_) {
        if (_pressedIds.add(item.id)) {
          setState(() {});
          _sendMappedKey(item.code, true);
        }
      },
      onPointerUp: (_) {
        if (_pressedIds.remove(item.id)) {
          setState(() {});
          _sendMappedKey(item.code, false);
        }
      },
      onPointerCancel: (_) {
        if (_pressedIds.remove(item.id)) {
          setState(() {});
          _sendMappedKey(item.code, false);
        }
      },
      child: Container(
        width: item.size,
        height: item.size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: pressed
              ? const Color(0xCC2F80ED)
              : (isMouse ? const Color(0x991E293B) : const Color(0x88141922)),
          border: Border.all(
            color: pressed
                ? const Color(0xFF93C5FD)
                : (isMouse ? const Color(0xAA60A5FA) : const Color(0x66FFFFFF)),
            width: isMouse ? 1.6 : 1.2,
          ),
        ),
        child: Text(
          item.label,
          maxLines: 1,
          overflow: TextOverflow.clip,
          style: TextStyle(
            color: Colors.white,
            fontSize: item.label.length > 2 ? 11.5 : 14,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _WasdStick extends StatefulWidget {
  final double size;
  final void Function(String vk, bool down) onKeyChange;

  const _WasdStick({required this.size, required this.onKeyChange});

  @override
  State<_WasdStick> createState() => _WasdStickState();
}

class _WasdStickState extends State<_WasdStick> {
  int? _pointerId;
  Offset _vec = Offset.zero;
  bool _w = false;
  bool _a = false;
  bool _s = false;
  bool _d = false;

  void _syncKeys(bool nw, bool na, bool ns, bool nd) {
    if (nw != _w) {
      _w = nw;
      widget.onKeyChange('VK_W', nw);
    }
    if (na != _a) {
      _a = na;
      widget.onKeyChange('VK_A', na);
    }
    if (ns != _s) {
      _s = ns;
      widget.onKeyChange('VK_S', ns);
    }
    if (nd != _d) {
      _d = nd;
      widget.onKeyChange('VK_D', nd);
    }
  }

  void _update(Offset localPos) {
    final radius = widget.size / 2;
    final maxTravel = radius * 0.68;
    final delta = (localPos - Offset(radius, radius)) / maxTravel;
    final clamped = delta.distance > 1 ? delta / delta.distance : delta;
    setState(() => _vec = clamped);
    const deadzone = 0.25;
    _syncKeys(
      clamped.dy < -deadzone,
      clamped.dx < -deadzone,
      clamped.dy > deadzone,
      clamped.dx > deadzone,
    );
  }

  void _release() {
    _pointerId = null;
    setState(() => _vec = Offset.zero);
    _syncKeys(false, false, false, false);
  }

  @override
  void dispose() {
    _syncKeys(false, false, false, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final knob = widget.size * 0.40;
    final travel = widget.size * 0.28;
    final active = _pointerId != null;

    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (e) {
        if (_pointerId == null) {
          _pointerId = e.pointer;
          _update(e.localPosition);
        }
      },
      onPointerMove: (e) {
        if (_pointerId == e.pointer) _update(e.localPosition);
      },
      onPointerUp: (e) {
        if (_pointerId == e.pointer) _release();
      },
      onPointerCancel: (e) {
        if (_pointerId == e.pointer) _release();
      },
      child: SizedBox.square(
        dimension: widget.size,
        child: DecoratedBox(
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: const Color(0x66141922),
            border: Border.all(
              color: active ? const Color(0xFF60A5FA) : const Color(0x55FFFFFF),
              width: 1.5,
            ),
          ),
          child: Stack(
            alignment: Alignment.center,
            children: [
              const Positioned(top: 5, child: Text('W', style: TextStyle(color: Colors.white54, fontSize: 10, fontWeight: FontWeight.w700))),
              const Positioned(bottom: 5, child: Text('S', style: TextStyle(color: Colors.white54, fontSize: 10, fontWeight: FontWeight.w700))),
              const Positioned(left: 7, child: Text('A', style: TextStyle(color: Colors.white54, fontSize: 10, fontWeight: FontWeight.w700))),
              const Positioned(right: 7, child: Text('D', style: TextStyle(color: Colors.white54, fontSize: 10, fontWeight: FontWeight.w700))),
              Transform.translate(
                offset: _vec * travel,
                child: Container(
                  width: knob,
                  height: knob,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: active ? const Color(0xDD2F80ED) : const Color(0xAA2A3442),
                    border: Border.all(color: Colors.white70, width: 1.2),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
