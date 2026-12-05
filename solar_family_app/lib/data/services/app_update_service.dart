import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppUpdateRelease {
  const AppUpdateRelease({
    required this.versionCode,
    required this.versionName,
    required this.apkUrl,
    this.releaseNotes = '',
    this.updatedAt = '',
  });

  final int versionCode;
  final String versionName;
  final String apkUrl;
  final String releaseNotes;
  final String updatedAt;

  factory AppUpdateRelease.fromJson(Map<String, dynamic> json) {
    return AppUpdateRelease(
      versionCode: (json['version_code'] as num?)?.toInt() ?? 0,
      versionName: (json['version_name'] as String?) ?? '',
      apkUrl: (json['apk_url'] as String?) ?? '',
      releaseNotes: (json['release_notes'] as String?) ?? '',
      updatedAt: (json['updated_at'] as String?) ?? '',
    );
  }
}

class InstalledAppVersion {
  const InstalledAppVersion({
    required this.versionCode,
    required this.versionName,
  });

  final int versionCode;
  final String versionName;
}

/// Gestiona la detección, descarga automática e instalación en sitio (OTA)
/// de nuevas versiones familiares sin depender de Play Store ni WhatsApp.
class AppUpdateService {
  static const String manifestUrl =
      'https://raw.githubusercontent.com/Federman9929/Dashboard_Solar/main/app_update.json';
  static const String _prefLastCheckMs = 'last_app_update_check_ms';
  static const String _prefLastBgNotifiedCode = 'last_bg_notified_update_code';
  static const String _prefInstalledVersionCode = 'installed_app_version_code';
  static const int _fallbackVersionCode = 4;
  static const Duration _autoCheckCooldown = Duration(minutes: 15);

  static const MethodChannel _channel =
      MethodChannel('com.hogar.solar_family_monitor/app_updater');

  static bool _flowInProgress = false;

  static Future<InstalledAppVersion> getInstalledVersion() async {
    if (kIsWeb || !Platform.isAndroid) {
      return const InstalledAppVersion(versionCode: 4, versionName: '1.1.2');
    }
    try {
      final raw =
          await _channel.invokeMapMethod<String, dynamic>('getAppVersionInfo');
      if (raw != null) {
        final code = (raw['versionCode'] as num?)?.toInt() ?? 4;
        final name = (raw['versionName'] as String?) ?? '1.1.2';
        try {
          final prefs = await SharedPreferences.getInstance();
          await prefs.setInt(_prefInstalledVersionCode, code);
        } catch (_) {}
        return InstalledAppVersion(versionCode: code, versionName: name);
      }
    } catch (_) {}
    return const InstalledAppVersion(versionCode: 4, versionName: '1.1.2');
  }

  static bool isUpdateAvailable(
    AppUpdateRelease remote,
    int installedVersionCode,
  ) {
    return remote.versionCode > installedVersionCode &&
        remote.apkUrl.startsWith('http');
  }

  static Future<AppUpdateRelease?> fetchLatestRelease({
    http.Client? client,
  }) async {
    final httpClient = client ?? http.Client();
    final bool ownClient = client == null;
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final uri = Uri.parse('$manifestUrl?t=$ts');
      final res =
          await httpClient.get(uri).timeout(const Duration(seconds: 10));
      if (res.statusCode != 200) return null;
      final decoded = jsonDecode(res.body);
      if (decoded is! Map<String, dynamic>) return null;
      return AppUpdateRelease.fromJson(decoded);
    } catch (_) {
      return null;
    } finally {
      if (ownClient) {
        httpClient.close();
      }
    }
  }

  static Future<bool> canRequestPackageInstalls() async {
    if (kIsWeb || !Platform.isAndroid) return true;
    try {
      return await _channel.invokeMethod<bool>('canRequestPackageInstalls') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> openUnknownAppSourcesSettings() async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('openUnknownAppSourcesSettings') ??
          false;
    } catch (_) {
      return false;
    }
  }

  static Future<bool> installApk(String filePath) async {
    if (kIsWeb || !Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'installApk',
            {'path': filePath},
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Descarga el APK con seguimiento de progreso y verifica cabecera ZIP/APK ('PK').
  static Future<String?> downloadApk(
    String apkUrl, {
    void Function(int receivedBytes, int? totalBytes)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final dir = await getTemporaryDirectory();
    final targetPath = '${dir.path}/monitor_solar_update.apk';
    final tmpPath = '$targetPath.part';
    final tmpFile = File(tmpPath);
    if (await tmpFile.exists()) {
      await tmpFile.delete();
    }

    final client = http.Client();
    IOSink? sink;
    try {
      final ts = DateTime.now().millisecondsSinceEpoch;
      final separator = apkUrl.contains('?') ? '&' : '?';
      final request = http.Request('GET', Uri.parse('$apkUrl${separator}t=$ts'));
      final response =
          await client.send(request).timeout(const Duration(seconds: 30));
      if (response.statusCode != 200) {
        return null;
      }

      final totalBytes = response.contentLength;
      int received = 0;
      final outSink = tmpFile.openWrite();
      sink = outSink;

      await for (final chunk in response.stream) {
        if (isCancelled != null && isCancelled()) {
          await outSink.close();
          sink = null;
          if (await tmpFile.exists()) await tmpFile.delete();
          return null;
        }
        outSink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, totalBytes);
      }

      await outSink.flush();
      await outSink.close();
      sink = null;

      // Validar tamaño mínimo razonable (> 2 MB) y firma ZIP ('PK') de todo APK válido
      final length = await tmpFile.length();
      if (length < 2 * 1024 * 1024) {
        await tmpFile.delete();
        return null;
      }
      final raf = await tmpFile.open();
      final header = await raf.read(2);
      await raf.close();
      if (header.length < 2 || header[0] != 0x50 || header[1] != 0x4B) {
        await tmpFile.delete();
        return null;
      }

      final finalFile = File(targetPath);
      if (await finalFile.exists()) {
        await finalFile.delete();
      }
      await tmpFile.rename(targetPath);
      return targetPath;
    } catch (_) {
      try {
        await sink?.close();
        if (await tmpFile.exists()) await tmpFile.delete();
      } catch (_) {}
      return null;
    } finally {
      client.close();
    }
  }

  /// Verifica en segundo plano (máximo una vez cada 12 horas) si existe una nueva versión
  /// y devuelve los datos si no se ha notificado aún.
  static Future<AppUpdateRelease?> checkBackgroundUpdateNotificationEligible() async {
    if (kIsWeb || !Platform.isAndroid) return null;
    final prefs = await SharedPreferences.getInstance();
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final lastBgCheck = prefs.getInt('last_bg_update_check_ms') ?? 0;
    if (nowMs - lastBgCheck < const Duration(hours: 12).inMilliseconds) {
      return null;
    }
    await prefs.setInt('last_bg_update_check_ms', nowMs);

    final installedCode =
        prefs.getInt(_prefInstalledVersionCode) ?? _fallbackVersionCode;
    final remote = await fetchLatestRelease();
    if (remote == null || !isUpdateAvailable(remote, installedCode)) {
      return null;
    }
    final lastNotifiedCode = prefs.getInt(_prefLastBgNotifiedCode) ?? 0;
    if (lastNotifiedCode >= remote.versionCode) {
      return null;
    }
    await prefs.setInt(_prefLastBgNotifiedCode, remote.versionCode);
    return remote;
  }

  /// Comprueba actualizaciones al abrir la app (o manualmente) y descarga/instala automáticamente.
  static Future<void> checkAndInstallUpdate(
    BuildContext context, {
    bool manual = false,
  }) async {
    if (kIsWeb || !Platform.isAndroid) return;
    if (_flowInProgress) return;
    _flowInProgress = true;

    try {
      final prefs = await SharedPreferences.getInstance();
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      if (!manual) {
        final lastCheck = prefs.getInt(_prefLastCheckMs) ?? 0;
        if (nowMs - lastCheck < _autoCheckCooldown.inMilliseconds) {
          return;
        }
      }
      await prefs.setInt(_prefLastCheckMs, nowMs);

      final installed = await getInstalledVersion();
      final remote = await fetchLatestRelease();
      if (!context.mounted) return;

      if (remote == null) {
        if (manual) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('No se pudo consultar actualizaciones. Revisa tu internet.'),
            ),
          );
        }
        return;
      }

      if (!isUpdateAvailable(remote, installed.versionCode)) {
        if (manual) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                'Ya tienes la última versión (v${installed.versionName})',
              ),
            ),
          );
        }
        return;
      }

      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogCtx) => _AutoUpdateDialog(release: remote),
      );
    } finally {
      _flowInProgress = false;
    }
  }
}

class _AutoUpdateDialog extends StatefulWidget {
  const _AutoUpdateDialog({required this.release});

  final AppUpdateRelease release;

  @override
  State<_AutoUpdateDialog> createState() => _AutoUpdateDialogState();
}

class _AutoUpdateDialogState extends State<_AutoUpdateDialog>
    with WidgetsBindingObserver {
  double? _progress;
  int _receivedBytes = 0;
  int? _totalBytes;
  bool _downloading = true;
  bool _needsPermission = false;
  bool _cancelled = false;
  String? _downloadedPath;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _startDownload();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed &&
        _needsPermission &&
        _downloadedPath != null &&
        !_cancelled) {
      _attemptInstall();
    }
  }

  Future<void> _startDownload() async {
    setState(() {
      _downloading = true;
      _errorText = null;
      _needsPermission = false;
      _progress = 0.0;
    });

    final path = await AppUpdateService.downloadApk(
      widget.release.apkUrl,
      isCancelled: () => _cancelled,
      onProgress: (received, total) {
        if (!mounted || _cancelled) return;
        setState(() {
          _receivedBytes = received;
          _totalBytes = total;
          if (total != null && total > 0) {
            _progress = (received / total).clamp(0.0, 1.0);
          } else {
            _progress = null;
          }
        });
      },
    );

    if (!mounted || _cancelled) return;

    if (path == null) {
      setState(() {
        _downloading = false;
        _errorText = 'Error al descargar la actualización.';
      });
      return;
    }

    _downloadedPath = path;
    await _attemptInstall();
  }

  Future<void> _attemptInstall() async {
    final path = _downloadedPath;
    if (path == null) return;
    final allowed = await AppUpdateService.canRequestPackageInstalls();
    if (!mounted) return;

    if (!allowed) {
      setState(() {
        _downloading = false;
        _needsPermission = true;
      });
      return;
    }

    final ok = await AppUpdateService.installApk(path);
    if (!mounted) return;
    if (ok) {
      Navigator.of(context).pop();
    } else {
      setState(() {
        _downloading = false;
        _errorText = 'No se pudo abrir el instalador de Android.';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final mbDone = (_receivedBytes / (1024 * 1024)).toStringAsFixed(1);
    final mbTotal = _totalBytes != null && _totalBytes! > 0
        ? ' / ${(_totalBytes! / (1024 * 1024)).toStringAsFixed(1)} MB'
        : ' MB';

    return AlertDialog(
      backgroundColor: const Color(0xFF161F30),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
      title: Row(
        children: [
          const Icon(Icons.system_update_rounded, color: Color(0xFF00E676)),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Nueva versión v${widget.release.versionName}',
              style: const TextStyle(color: Colors.white, fontSize: 16),
            ),
          ),
        ],
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.release.releaseNotes.isNotEmpty) ...[
            Text(
              widget.release.releaseNotes,
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
            const SizedBox(height: 12),
          ],
          if (_downloading) ...[
            LinearProgressIndicator(
              value: _progress,
              backgroundColor: Colors.white12,
              color: const Color(0xFF00E676),
              minHeight: 7,
              borderRadius: BorderRadius.circular(6),
            ),
            const SizedBox(height: 8),
            Text(
              'Descargando automáticamente... $mbDone$mbTotal'
              '${_progress != null ? ' (${(_progress! * 100).round()}%)' : ''}',
              style: const TextStyle(color: Colors.white70, fontSize: 12),
            ),
          ] else if (_needsPermission) ...[
            const Text(
              'Descarga lista. Activa "Permitir desde esta fuente" una única vez para instalar las actualizaciones automáticamente.',
              style: TextStyle(color: Color(0xFFFFB300), fontSize: 12),
            ),
          ] else if (_errorText != null) ...[
            Text(
              _errorText!,
              style: const TextStyle(color: Color(0xFFFF5252), fontSize: 12),
            ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            _cancelled = true;
            Navigator.of(context).pop();
          },
          child: const Text('Más tarde', style: TextStyle(color: Colors.white54)),
        ),
        if (_needsPermission) ...[
          TextButton(
            onPressed: () async {
              await AppUpdateService.openUnknownAppSourcesSettings();
            },
            child: const Text(
              'Activar permiso',
              style: TextStyle(color: Color(0xFFFFB300)),
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF00E676),
              foregroundColor: Colors.black,
            ),
            onPressed: _attemptInstall,
            child: const Text('Instalar ahora'),
          ),
        ] else if (_errorText != null)
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF40C4FF),
              foregroundColor: Colors.black,
            ),
            onPressed: _startDownload,
            child: const Text('Reintentar'),
          ),
      ],
    );
  }
}
