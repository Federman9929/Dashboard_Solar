import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:shared_preferences/shared_preferences.dart';

import '../../domain/models/battery_alert_mode.dart';
import '../../domain/models/solar_energy_stats.dart';
import '../../domain/models/solar_reading.dart';
import '../services/mqtt_solar_service.dart';
import '../services/notification_alert_service.dart';
import '../services/solar_home_widget_service.dart';

/// Repositorio central del sistema solar familiar.
/// Coordina la conexión MQTT local con la MacBook, conserva las ventanas de
/// datos en tiempo real y de 24 horas, actualiza la notificación permanente
/// y dispara alertas críticas cuando la batería cae por debajo del 30%.
class SolarRepository {
  SolarRepository({
    required MqttSolarService mqttService,
    required NotificationAndAlertService notificationService,
  })  : _mqttService = mqttService,
        _notificationService = notificationService;

  final MqttSolarService _mqttService;
  final NotificationAndAlertService _notificationService;

  static const String _prefBrokerHost = 'mqtt_broker_host';
  static const String _prefBrokerPort = 'mqtt_broker_port';
  static const String _prefCloudHost = 'cloud_mqtt_host';
  static const String _prefCloudPort = 'cloud_mqtt_port';
  static const String _prefCloudUser = 'cloud_mqtt_user';
  static const String _prefCloudPass = 'cloud_mqtt_pass';
  static const String _prefCloudTls = 'cloud_mqtt_tls';
  static const String _prefTelegramToken = 'telegram_bot_token';
  static const String _prefTelegramChatId = 'telegram_chat_id';
  static const String _prefDemoMode = 'demo_mode_enabled';
  static const String _prefCriticalThreshold = 'critical_soc_threshold';
  static const String _prefAlertMode = 'battery_alert_mode';
  static const String _prefKwhTariffCop = 'kwh_tariff_cop';
  static const String _prefWeeklyReportPhone = 'weekly_report_phone';
  static const String _prefCachedStatsJson = 'cached_energy_stats_json';
  static const String _prefCachedStatsDate = 'cached_energy_stats_date';

  String _brokerHost = '192.168.0.224';
  int _brokerPort = 1883;
  String _cloudHost = '';
  int _cloudPort = 8883;
  String _cloudUsername = '';
  String _cloudPassword = '';
  bool _cloudUseTls = true;
  bool _pendingCloudConfigSync = false;
  String _telegramBotToken = '';
  String _telegramChatId = '';
  bool _demoMode = false;
  double _criticalSocThreshold = 30.0;
  BatteryAlertMode _alertMode = BatteryAlertMode.simpleNotification;
  double _kwhTariffCop = 850.0;
  String _weeklyReportPhone = '';
  Timer? _demoTimer;

  String get brokerHost => _brokerHost;
  int get brokerPort => _brokerPort;
  String get cloudHost => _cloudHost;
  int get cloudPort => _cloudPort;
  String get cloudUsername => _cloudUsername;
  String get cloudPassword => _cloudPassword;
  bool get cloudUseTls => _cloudUseTls;
  String get telegramBotToken => _telegramBotToken;
  String get telegramChatId => _telegramChatId;
  bool get demoMode => _demoMode;
  double get criticalSocThreshold => _criticalSocThreshold;
  BatteryAlertMode get alertMode => _alertMode;
  double get kwhTariffCop => _kwhTariffCop;
  String get weeklyReportPhone => _weeklyReportPhone;
  bool get isAlarmRinging => _notificationService.isRinging;

  Stream<MqttConnectionStateStatus> get connectionStream =>
      _mqttService.connectionStream;
  Stream<MqttDiagnosticsSnapshot> get diagnosticsStream =>
      _mqttService.diagnosticsStream;
  MqttDiagnosticsSnapshot get currentDiagnostics =>
      _mqttService.currentDiagnostics;

  bool _hasActiveAlertBanner = false;

  final _readingStreamController = StreamController<SolarReading>.broadcast();
  final _history24hController =
      StreamController<List<SolarReading>>.broadcast();
  final _realtimeWindowController =
      StreamController<List<SolarReading>>.broadcast();
  final _criticalAlertBannerController =
      StreamController<SolarReading?>.broadcast();
  final _energyStatsController =
      StreamController<SolarEnergyStatsBundle>.broadcast();

  Stream<SolarReading> get readingStream => _readingStreamController.stream;
  Stream<List<SolarReading>> get history24hStream =>
      _history24hController.stream;
  Stream<List<SolarReading>> get realtimeWindowStream =>
      _realtimeWindowController.stream;
  Stream<SolarReading?> get criticalAlertBannerStream =>
      _criticalAlertBannerController.stream;
  Stream<SolarEnergyStatsBundle> get energyStatsStream =>
      _energyStatsController.stream;

  SolarEnergyStatsBundle _currentStats = SolarEnergyStatsBundle.initial();
  SolarEnergyStatsBundle get currentStats => _currentStats;
  int? _lastLiveStatsEpochMs;
  int _lastStatsSaveMs = 0;

  final List<SolarReading> _history24h = [];
  final List<SolarReading> _realtimeReadings = [];
  double? _lastSmoothedSoc;

  List<SolarReading> get history24h => List.unmodifiable(_history24h);
  List<SolarReading> get realtimeReadings =>
      List.unmodifiable(_realtimeReadings);

  /// Línea de tiempo unificada e inmutable hacia el pasado que combina el
  /// historial de 24h con la ventana de alta resolución (1s).
  List<SolarReading> get unifiedTimeline {
    if (_realtimeReadings.isEmpty) return List.unmodifiable(_history24h);
    if (_history24h.isEmpty) return List.unmodifiable(_realtimeReadings);

    final firstRealtimeMs = _realtimeReadings.first.epochMs;
    final merged = <SolarReading>[
      for (final h in _history24h)
        if (h.epochMs < firstRealtimeMs) h,
      ..._realtimeReadings,
    ];
    return merged;
  }

  Future<void> initialize() async {
    // Inicializar notificaciones sin bloquear si el usuario tarda en aceptar el diálogo de permisos
    unawaited(_notificationService.initialize());

    final prefs = await SharedPreferences.getInstance();
    _brokerHost = prefs.getString(_prefBrokerHost) ?? '192.168.0.224';
    _brokerPort = prefs.getInt(_prefBrokerPort) ?? 1883;
    _cloudHost = prefs.getString(_prefCloudHost) ?? '';
    _cloudPort = prefs.getInt(_prefCloudPort) ?? 8883;
    _cloudUsername = prefs.getString(_prefCloudUser) ?? '';
    _cloudPassword = prefs.getString(_prefCloudPass) ?? '';
    _cloudUseTls = prefs.getBool(_prefCloudTls) ?? true;
    _telegramBotToken = prefs.getString(_prefTelegramToken) ?? '';
    _telegramChatId = prefs.getString(_prefTelegramChatId) ?? '';
    _demoMode = prefs.getBool(_prefDemoMode) ?? false;
    _criticalSocThreshold = prefs.getDouble(_prefCriticalThreshold) ?? 30.0;
    _alertMode = BatteryAlertMode.fromCode(prefs.getString(_prefAlertMode));
    _kwhTariffCop = prefs.getDouble(_prefKwhTariffCop) ?? 850.0;
    _weeklyReportPhone = prefs.getString(_prefWeeklyReportPhone) ?? '';
    _currentStats = SolarEnergyStatsBundle.initial(tariff: _kwhTariffCop);

    // Restaurar estadísticas en caché para evitar mostrar $0 al abrir
    final cachedStatsRaw = prefs.getString(_prefCachedStatsJson);
    final cachedStatsDate = prefs.getString(_prefCachedStatsDate);
    final todayStr = _todayDateKey();
    if (cachedStatsRaw != null && cachedStatsRaw.isNotEmpty) {
      try {
        final map = jsonDecode(cachedStatsRaw) as Map<String, dynamic>;
        final restored =
            SolarEnergyStatsBundle.fromJson(map, isFromBackend: false)
                .withTariff(_kwhTariffCop);
        if (cachedStatsDate == todayStr) {
          _currentStats = restored;
        } else {
          // Nuevo día: conservar acumulado semanal/mensual pero reiniciar día en 0 hasta integrar hoy
          _currentStats = SolarEnergyStatsBundle(
            tariffCop: _kwhTariffCop,
            day: SolarEnergyPeriodStats.empty('Día'),
            week: restored.week,
            month: restored.month,
            updatedAtMs: DateTime.now().millisecondsSinceEpoch,
            isFromBackend: false,
          );
        }
        _energyStatsController.add(_currentStats);
      } catch (_) {}
    }

    // Solo pre-cargar curva sintética si el usuario activó explícitamente el modo Demo
    if (_demoMode) {
      _seedInitialHistoryIfNeeded();
      _history24hController.add(List.unmodifiable(_history24h));
      _bootstrapStatsFromTimelineIfNeeded();
    }

    // Escuchar telemetría MQTT en tiempo real (cada 1-2s)
    _mqttService.telemetryStream.listen((jsonMap) {
      if (_demoMode) return;
      final reading = SolarReading.fromJson(jsonMap);
      _processIncomingReading(reading);
    });

    // Escuchar lote de historial de 24h publicado por la MacBook
    // El backend ya envía puntos anclados a cubetas fijas de tiempo (epoch_ms // 180000)
    // y calibrados con las lecturas reales del BMS.
    _mqttService.historyStream.listen((pointsList) {
      if (_demoMode) return;
      final parsed = pointsList
          .map(SolarReading.fromJson)
          .toList(growable: false);
      if (parsed.isEmpty) return;

      _history24h
        ..clear()
        ..addAll(parsed);
      _history24hController.add(List.unmodifiable(_history24h));
      _bootstrapStatsFromTimelineIfNeeded();
    });

    // Escuchar alertas críticas emitidas por el backend en la MacBook
    _mqttService.alertStream.listen((alertJson) {
      final isTest = alertJson['is_test'] == true;
      final soc = (alertJson['battery_soc'] as num?)?.toDouble() ?? 25.0;
      final voltage =
          (alertJson['battery_voltage'] as num?)?.toDouble() ?? 46.2;
      final discharge =
          (alertJson['battery_discharge_w'] as num?)?.toDouble() ?? 1200.0;
      final loadW =
          (alertJson['load_power_w'] as num?)?.toDouble() ?? discharge;
      final criticalReading = SolarReading(
        timestamp: DateTime.now(),
        epochMs: DateTime.now().millisecondsSinceEpoch,
        batteryVoltage: voltage,
        batterySoc: soc,
        pvPowerW: 0.0,
        batteryPowerW: -discharge,
        batteryChargeW: 0.0,
        batteryDischargeW: discharge,
        loadPowerW: loadW,
        status: SolarSystemStatus.discharging,
        isCritical: true,
        sourceMode: isTest ? 'TEST_ALERTA' : 'ALERTA_MQTT',
      );
      if (isTest ||
          criticalReading.shouldTriggerLowBatteryAlert(
            threshold: _criticalSocThreshold,
          )) {
        _triggerCriticalAlertFlow(criticalReading, force: isTest);
      }
    });

    // Escuchar estadísticas agregadas de energía y ahorro enviadas por la MacBook
    _mqttService.statsStream.listen((statsJson) {
      final bundle = SolarEnergyStatsBundle.fromJson(
        statsJson,
        isFromBackend: true,
      ).withTariff(_kwhTariffCop);
      _currentStats = bundle;
      _lastLiveStatsEpochMs = DateTime.now().millisecondsSinceEpoch;
      _energyStatsController.add(bundle);
      unawaited(_persistStatsCache(bundle));
    });

    _mqttService.connectionStream.listen((status) {
      if (status == MqttConnectionStateStatus.connected &&
          _pendingCloudConfigSync &&
          !_mqttService.isUsingCloud) {
        _pendingCloudConfigSync = false;
        _sendCloudConfigCommand();
      }
    });

    if (_demoMode) {
      _startLocalDemoStream();
    } else {
      await _connectMqtt();
    }
  }

  Future<void> _connectMqtt() {
    return _mqttService.connect(
      host: _brokerHost,
      port: _brokerPort,
      cloudHost: _cloudHost,
      cloudPort: _cloudPort,
      cloudUsername: _cloudUsername,
      cloudPassword: _cloudPassword,
      cloudUseTls: _cloudUseTls,
    );
  }

  void _sendCloudConfigCommand() {
    _mqttService.sendCommand(
      'SET_CLOUD_CONFIG:${jsonEncode({
            'host': _cloudHost,
            'port': _cloudPort,
            'user': _cloudUsername,
            'pass': _cloudPassword,
            'tls': _cloudUseTls,
          })}',
    );
  }

  String _todayDateKey() {
    final now = DateTime.now();
    return '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
  }

  Future<void> _persistStatsCache(SolarEnergyStatsBundle bundle) async {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if ((nowMs - _lastStatsSaveMs) < 10000) return;
    _lastStatsSaveMs = nowMs;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefCachedStatsJson, jsonEncode(bundle.toJson()));
    await prefs.setString(_prefCachedStatsDate, _todayDateKey());
  }

  /// Integra el consumo acumulado del día desde el historial si aún no llega stats del backend
  /// o como respaldo automático para evitar mostrar $0 cuando hay historial de hoy.
  void _bootstrapStatsFromTimelineIfNeeded() {
    if (_currentStats.isFromBackend && _currentStats.day.loadEnergyKwh > 0) {
      return;
    }
    final timeline = unifiedTimeline;
    if (timeline.length < 2) return;

    final now = DateTime.now();
    final midnightMs =
        DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;

    final todayPoints = [
      for (final p in timeline)
        if (p.epochMs >= midnightMs) p,
    ];
    if (todayPoints.isEmpty) return;

    double pvKwh = 0.0;
    double loadKwh = 0.0;
    String startTime = '';

    for (int i = 0; i < todayPoints.length; i++) {
      final cur = todayPoints[i];
      if (startTime.isEmpty && cur.loadPowerW > 5.0) {
        final dt = DateTime.fromMillisecondsSinceEpoch(cur.epochMs);
        startTime =
            '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}';
      }
      if (i > 0) {
        final prev = todayPoints[i - 1];
        final dtS = ((cur.epochMs - prev.epochMs) / 1000.0).clamp(0.0, 900.0);
        final dtH = dtS / 3600.0;
        pvKwh += ((prev.pvPowerW + cur.pvPowerW) / 2.0) * dtH / 1000.0;
        loadKwh += ((prev.loadPowerW + cur.loadPowerW) / 2.0) * dtH / 1000.0;
      }
    }

    if (loadKwh <= _currentStats.day.loadEnergyKwh &&
        pvKwh <= _currentStats.day.pvEnergyKwh) {
      return;
    }

    final cov = loadKwh > 0.01
        ? ((pvKwh / loadKwh) * 100.0).clamp(0.0, 100.0)
        : 100.0;
    final dayPeriod = SolarEnergyPeriodStats(
      periodLabel: 'Día',
      pvEnergyKwh: pvKwh,
      loadEnergyKwh: loadKwh,
      savingsCop: loadKwh * _kwhTariffCop,
      solarCoveragePercent: cov,
      solarStartTime: startTime,
    );

    final weekLoad = math.max(_currentStats.week.loadEnergyKwh, loadKwh);
    final weekPv = math.max(_currentStats.week.pvEnergyKwh, pvKwh);
    final monthLoad = math.max(_currentStats.month.loadEnergyKwh, loadKwh);
    final monthPv = math.max(_currentStats.month.pvEnergyKwh, pvKwh);

    _currentStats = SolarEnergyStatsBundle(
      tariffCop: _kwhTariffCop,
      day: dayPeriod,
      week: SolarEnergyPeriodStats(
        periodLabel: 'Semana',
        pvEnergyKwh: weekPv,
        loadEnergyKwh: weekLoad,
        savingsCop: weekLoad * _kwhTariffCop,
        solarCoveragePercent:
            weekLoad > 0.01 ? ((weekPv / weekLoad) * 100.0).clamp(0, 100) : 100,
      ),
      month: SolarEnergyPeriodStats(
        periodLabel: 'Mes',
        pvEnergyKwh: monthPv,
        loadEnergyKwh: monthLoad,
        savingsCop: monthLoad * _kwhTariffCop,
        solarCoveragePercent: monthLoad > 0.01
            ? ((monthPv / monthLoad) * 100.0).clamp(0, 100)
            : 100,
      ),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      isFromBackend: _currentStats.isFromBackend,
    );
    _lastLiveStatsEpochMs = todayPoints.last.epochMs;
    _energyStatsController.add(_currentStats);
  }

  void _processIncomingReading(SolarReading rawReading) {
    // Suavizado causal sobre el nuevo punto actual sin tocar jamás los puntos pasados
    double effectiveSoc = rawReading.batterySoc;
    if (_lastSmoothedSoc != null && rawReading.sourceMode != 'TEST_ALERTA') {
      final diff = (effectiveSoc - _lastSmoothedSoc!).abs();
      if (diff <= 2.5) {
        effectiveSoc = double.parse(
          (_lastSmoothedSoc! * 0.80 + effectiveSoc * 0.20).toStringAsFixed(1),
        );
      } else {
        // Si hubo una recalibración de ancla BMS mayor a 2.5%, limpiar ventana de 1s previa
        // para que no quede un escalón artificial en la gráfica de 1m/10m.
        _realtimeReadings.clear();
      }
    }
    _lastSmoothedSoc = effectiveSoc;

    final reading = effectiveSoc == rawReading.batterySoc
        ? rawReading
        : SolarReading(
            timestamp: rawReading.timestamp,
            epochMs: rawReading.epochMs,
            batteryVoltage: rawReading.batteryVoltage,
            batterySoc: effectiveSoc,
            pvPowerW: rawReading.pvPowerW,
            batteryPowerW: rawReading.batteryPowerW,
            batteryChargeW: rawReading.batteryChargeW,
            batteryDischargeW: rawReading.batteryDischargeW,
            loadPowerW: rawReading.loadPowerW,
            status: rawReading.status,
            isCritical: effectiveSoc < _criticalSocThreshold,
            sourceMode: rawReading.sourceMode,
            isStale: rawReading.isStale,
            dataAgeSeconds: rawReading.dataAgeSeconds,
          );

    // 1. Mantener ventana en tiempo real de 10 minutos a 1s (600 puntos en RAM = <40KB)
    if (!reading.isStale) {
      _realtimeReadings.add(reading);
      if (_realtimeReadings.length > 600) {
        _realtimeReadings.removeAt(0);
      }
    }

    // 2. Añadir al historial cada 15 segundos solo si la lectura es fresca (no congelada)
    if (!reading.isStale &&
        (_history24h.isEmpty ||
            (reading.epochMs - _history24h.last.epochMs) >= 15 * 1000)) {
      _history24h.add(reading);
      if (_history24h.length > 720) {
        _history24h.removeAt(0);
      }
      _history24hController.add(List.unmodifiable(_history24h));
    }

    _realtimeWindowController.add(List.unmodifiable(_realtimeReadings));
    _readingStreamController.add(reading);

    // 2.5 Integrar energía y ahorro en vivo solo cuando los datos no están congelados
    if (rawReading.sourceMode != 'TEST_ALERTA') {
      final nowMs = reading.epochMs;
      if (!reading.isStale && _lastLiveStatsEpochMs != null) {
        final dtS = ((nowMs - _lastLiveStatsEpochMs!) / 1000.0).clamp(0.0, 15.0);
        if (dtS > 0) {
          final dtH = dtS / 3600.0;
          final deltaPv = (reading.pvPowerW * dtH) / 1000.0;
          final deltaLoad = (reading.loadPowerW * dtH) / 1000.0;
          if (deltaPv > 0 || deltaLoad > 0) {
            final dt = reading.timestamp;
            final startIfEmpty = reading.loadPowerW > 5.0
                ? '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}'
                : null;
            _currentStats = _currentStats.addLiveDelta(
              deltaPvKwh: deltaPv,
              deltaLoadKwh: deltaLoad,
              tariffCop: _kwhTariffCop,
              startTimeIfEmpty: startIfEmpty,
            );
            _energyStatsController.add(_currentStats);
            unawaited(_persistStatsCache(_currentStats));
          }
        }
      }
      _lastLiveStatsEpochMs = nowMs;
    }

    // 3. Actualizar Notificación Permanente y Widget de Inicio (con limitador para no bloquear Android)
    _notificationService.updatePersistentNotification(
      reading,
      threshold: _criticalSocThreshold,
    );
    unawaited(
      SolarHomeWidgetService.updateFromReading(
        reading: reading,
        todaySavingsCop: _currentStats.day.savingsCop,
        threshold: _criticalSocThreshold,
      ),
    );

    // 4. Evaluar umbral crítico configurable por el usuario (nunca disparar con datos congelados)
    final isTest = reading.sourceMode == 'TEST_ALERTA';
    if (isTest ||
        (!reading.isStale &&
            reading.shouldTriggerLowBatteryAlert(
              threshold: _criticalSocThreshold,
            ))) {
      _triggerCriticalAlertFlow(reading, force: isTest);
    } else {
      // Si se desconectó la carga (red pública), subió del umbral o está cargando:
      // detener alertas y reiniciar cooldown para la próxima vez.
      _notificationService.resetAlertCooldown();
      if (_hasActiveAlertBanner || _notificationService.isRinging) {
        unawaited(silenceCriticalAlert(snooze: false));
      }
    }
  }

  void _triggerCriticalAlertFlow(SolarReading reading, {bool force = false}) {
    _hasActiveAlertBanner = true;
    _criticalAlertBannerController.add(reading);
    _notificationService.triggerCriticalBatteryAlert(
      reading: reading,
      threshold: _criticalSocThreshold,
      alertMode: _alertMode,
      telegramBotToken: _telegramBotToken,
      telegramChatId: _telegramChatId,
      force: force,
    );
  }

  Future<void> updateAlertMode(BatteryAlertMode mode) async {
    _alertMode = mode;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefAlertMode, mode.code);
    if (mode == BatteryAlertMode.simpleNotification &&
        _notificationService.isRinging) {
      await silenceCriticalAlert(snooze: false);
    }
  }

  Future<void> silenceCriticalAlert({bool snooze = true}) async {
    _hasActiveAlertBanner = false;
    _criticalAlertBannerController.add(null);
    await _notificationService.stopCriticalAlarmSound(snooze: snooze);
  }

  Future<void> retryConnectionNow() async {
    if (_demoMode) return;
    await _connectMqtt();
  }

  Future<void> simulateCriticalAlertTest() async {
    final testSoc = (_criticalSocThreshold - 3.5).clamp(1.0, 99.0);
    final fakeCritical = SolarReading(
      timestamp: DateTime.now(),
      epochMs: DateTime.now().millisecondsSinceEpoch,
      batteryVoltage: 45.8,
      batterySoc: double.parse(testSoc.toStringAsFixed(1)),
      pvPowerW: 45.0,
      batteryPowerW: -1350.0,
      batteryChargeW: 0.0,
      batteryDischargeW: 1350.0,
      loadPowerW: 1395.0,
      status: SolarSystemStatus.discharging,
      isCritical: true,
      sourceMode: 'TEST_ALERTA',
    );
    _processIncomingReading(fakeCritical);
    _triggerCriticalAlertFlow(fakeCritical, force: true);
    _mqttService.sendCommand('TEST_CRITICAL_ALERT');
  }

  Future<void> updateCriticalThreshold(double newThreshold) async {
    _criticalSocThreshold = newThreshold.clamp(5.0, 95.0);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_prefCriticalThreshold, _criticalSocThreshold);

    _mqttService.sendCommand(
      'SET_THRESHOLD:${_criticalSocThreshold.toStringAsFixed(1)}',
    );

    if (_realtimeReadings.isNotEmpty) {
      final latest = _realtimeReadings.last;
      _notificationService.updatePersistentNotification(
        latest,
        threshold: _criticalSocThreshold,
      );
      if (latest.shouldTriggerLowBatteryAlert(
        threshold: _criticalSocThreshold,
      )) {
        _triggerCriticalAlertFlow(latest, force: true);
      } else {
        await silenceCriticalAlert(snooze: false);
      }
    }
  }

  Future<void> updateSettings({
    required String host,
    required int port,
    required String telegramToken,
    required String telegramChatId,
    required bool demoMode,
    double? criticalThreshold,
    BatteryAlertMode? alertMode,
    double? kwhTariffCop,
    String? weeklyReportPhone,
    String? cloudHost,
    int? cloudPort,
    String? cloudUsername,
    String? cloudPassword,
    bool? cloudUseTls,
  }) async {
    _brokerHost = host.trim();
    _brokerPort = port;
    if (cloudHost != null) _cloudHost = cloudHost.trim();
    if (cloudPort != null) _cloudPort = cloudPort;
    if (cloudUsername != null) _cloudUsername = cloudUsername.trim();
    if (cloudPassword != null) _cloudPassword = cloudPassword;
    if (cloudUseTls != null) _cloudUseTls = cloudUseTls;
    _telegramBotToken = telegramToken.trim();
    _telegramChatId = telegramChatId.trim();
    _demoMode = demoMode;
    if (criticalThreshold != null) {
      _criticalSocThreshold = criticalThreshold.clamp(5.0, 95.0);
    }
    if (alertMode != null) {
      _alertMode = alertMode;
    }
    if (kwhTariffCop != null) {
      _kwhTariffCop = kwhTariffCop.clamp(50.0, 5000.0);
    }
    if (weeklyReportPhone != null) {
      _weeklyReportPhone = weeklyReportPhone.trim();
    }

    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefBrokerHost, _brokerHost);
    await prefs.setInt(_prefBrokerPort, _brokerPort);
    await prefs.setString(_prefCloudHost, _cloudHost);
    await prefs.setInt(_prefCloudPort, _cloudPort);
    await prefs.setString(_prefCloudUser, _cloudUsername);
    await prefs.setString(_prefCloudPass, _cloudPassword);
    await prefs.setBool(_prefCloudTls, _cloudUseTls);
    await prefs.setString(_prefTelegramToken, _telegramBotToken);
    await prefs.setString(_prefTelegramChatId, _telegramChatId);
    await prefs.setBool(_prefDemoMode, _demoMode);
    await prefs.setDouble(_prefCriticalThreshold, _criticalSocThreshold);
    await prefs.setString(_prefAlertMode, _alertMode.code);
    await prefs.setDouble(_prefKwhTariffCop, _kwhTariffCop);
    await prefs.setString(_prefWeeklyReportPhone, _weeklyReportPhone);

    // Actualizar inmediatamente el ahorro calculado con la nueva tarifa
    _currentStats = _currentStats.withTariff(_kwhTariffCop);
    _energyStatsController.add(_currentStats);
    _lastStatsSaveMs = 0; // Permitir guardar caché de inmediato
    unawaited(_persistStatsCache(_currentStats));

    _mqttService.sendCommand(
      'SET_THRESHOLD:${_criticalSocThreshold.toStringAsFixed(1)}',
    );
    _mqttService.sendCommand(
      'SET_REPORT_CONFIG:{"phone":"$_weeklyReportPhone","tariff":$_kwhTariffCop}',
    );
    if (cloudHost != null ||
        cloudUsername != null ||
        cloudPassword != null ||
        cloudPort != null) {
      _pendingCloudConfigSync = true;
      if (_mqttService.status == MqttConnectionStateStatus.connected &&
          !_mqttService.isUsingCloud) {
        _pendingCloudConfigSync = false;
        _sendCloudConfigCommand();
      }
    }

    _demoTimer?.cancel();
    if (_demoMode) {
      await _mqttService.disconnectManual();
      _startLocalDemoStream();
    } else {
      await _connectMqtt();
    }
  }

  void _seedInitialHistoryIfNeeded() {
    if (_history24h.isNotEmpty) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final startMs = nowMs - (24 * 3600 * 1000);
    const stepMs = 10 * 60 * 1000; // cada 10 min (144 puntos)
    final rng = math.Random(42);
    double soc = 64.0;

    for (int ts = startMs; ts <= nowMs; ts += stepMs) {
      final dt = DateTime.fromMillisecondsSinceEpoch(ts);
      final hour = dt.hour + dt.minute / 60.0;
      double pv = 0.0;
      if (hour >= 6.5 && hour <= 18.5) {
        final sun = math.sin(math.pi * (hour - 6.5) / 12.0);
        pv = math.max(0.0, 2300.0 * math.pow(sun, 1.3) + (rng.nextDouble() - 0.5) * 90);
      }
      final load = 360.0 + 210.0 * math.pow(math.sin((hour - 19.0) * math.pi / 12.0), 2);
      final netBatt = pv - load;
      final chargeW = netBatt > 0 ? netBatt : 0.0;
      final dischargeW = netBatt < 0 ? netBatt.abs() : 0.0;
      soc = (soc + (netBatt * (10.0 / 60.0)) / 5000.0 * 100.0).clamp(24.0, 100.0);
      final voltage = 46.0 + (soc / 100.0) * 8.2;
      final status = netBatt > 20
          ? SolarSystemStatus.charging
          : netBatt < -20
              ? SolarSystemStatus.discharging
              : SolarSystemStatus.idle;

      _history24h.add(
        SolarReading(
          timestamp: dt,
          epochMs: ts,
          batteryVoltage: double.parse(voltage.toStringAsFixed(2)),
          batterySoc: double.parse(soc.toStringAsFixed(1)),
          pvPowerW: double.parse(pv.toStringAsFixed(1)),
          batteryPowerW: double.parse(netBatt.toStringAsFixed(1)),
          batteryChargeW: double.parse(chargeW.toStringAsFixed(1)),
          batteryDischargeW: double.parse(dischargeW.toStringAsFixed(1)),
          loadPowerW: double.parse(load.toStringAsFixed(1)),
          status: status,
          isCritical: false,
          sourceMode: 'HISTORIAL',
        ),
      );
    }
  }

  void _startLocalDemoStream() {
    _demoTimer?.cancel();
    double demoSoc = 76.0;
    _demoTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      final now = DateTime.now();
      final t = now.millisecondsSinceEpoch / 1000.0;
      final pv = math.max(0.0, 1250.0 * math.sin(t / 18.0) + 950.0);
      final load = 720.0 + 380.0 * math.cos(t / 11.0);
      final net = pv - load;
      demoSoc = (demoSoc + net / 15000.0).clamp(25.0, 99.0);
      final voltage = 46.2 + (demoSoc / 100.0) * 8.0;

      final reading = SolarReading(
        timestamp: now,
        epochMs: now.millisecondsSinceEpoch,
        batteryVoltage: double.parse(voltage.toStringAsFixed(2)),
        batterySoc: double.parse(demoSoc.toStringAsFixed(1)),
        pvPowerW: double.parse(pv.toStringAsFixed(1)),
        batteryPowerW: double.parse(net.toStringAsFixed(1)),
        batteryChargeW: net > 0 ? double.parse(net.toStringAsFixed(1)) : 0.0,
        batteryDischargeW:
            net < 0 ? double.parse(net.abs().toStringAsFixed(1)) : 0.0,
        loadPowerW: double.parse(load.toStringAsFixed(1)),
        status: net > 20
            ? SolarSystemStatus.charging
            : net < -20
                ? SolarSystemStatus.discharging
                : SolarSystemStatus.idle,
        isCritical: demoSoc < 30.0,
        sourceMode: 'DEMO_LOCAL',
      );
      _processIncomingReading(reading);
    });
  }

  Future<void> dispose() async {
    _demoTimer?.cancel();
    await _mqttService.dispose();
    await _readingStreamController.close();
    await _history24hController.close();
    await _realtimeWindowController.close();
    await _criticalAlertBannerController.close();
    await _energyStatsController.close();
  }
}
