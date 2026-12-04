import 'package:flutter_test/flutter_test.dart';
import 'package:solar_family_monitor/data/services/app_update_service.dart';
import 'package:solar_family_monitor/data/services/background_solar_worker.dart';
import 'package:solar_family_monitor/data/services/mqtt_solar_service.dart';
import 'package:solar_family_monitor/data/services/solar_pdf_report_service.dart';
import 'package:solar_family_monitor/domain/models/battery_alert_mode.dart';
import 'package:solar_family_monitor/domain/models/solar_energy_stats.dart';
import 'package:solar_family_monitor/domain/models/solar_reading.dart';

void main() {
  test('SolarReading parsea JSON y asigna semáforo verde/rojo', () {
    final reading = SolarReading.fromJson({
      'epoch_ms': 1700000000000,
      'battery_voltage': 52.4,
      'battery_soc': 85.0,
      'pv_power_w': 1500.0,
      'battery_power_w': 900.0,
      'battery_charge_w': 900.0,
      'battery_discharge_w': 0.0,
      'load_power_w': 600.0,
      'status': 'cargando',
      'is_critical': false,
      'source_mode': 'SIMULATOR',
    });

    expect(reading.batterySoc, 85.0);
    expect(reading.isHealthyGreen, isTrue);
    expect(reading.statusEmoji, '🟢');
  });

  test('BatteryAlertMode parsea correctamente código de modo', () {
    expect(BatteryAlertMode.fromCode('alarm'), BatteryAlertMode.immediateAlarm);
    expect(BatteryAlertMode.fromCode('simple'), BatteryAlertMode.simpleNotification);
    expect(BatteryAlertMode.fromCode(null), BatteryAlertMode.simpleNotification);
    expect(BatteryAlertMode.fromCode('other'), BatteryAlertMode.simpleNotification);
  });

  test('SolarEnergyStatsBundle integra consumo de casa en vivo y calcula ahorro COP', () {
    final initial = SolarEnergyStatsBundle.initial(tariff: 850.0);
    // Simular consumo de 2.0 kWh de carga de casa y 3.0 kWh solar
    final updated = initial.addLiveDelta(
      deltaPvKwh: 3.0,
      deltaLoadKwh: 2.0,
      tariffCop: 850.0,
      startTimeIfEmpty: '08:25',
    );

    expect(updated.day.loadEnergyKwh, closeTo(2.0, 0.001));
    expect(updated.day.pvEnergyKwh, closeTo(3.0, 0.001));
    expect(updated.day.savingsCop, closeTo(1700.0, 0.1));
    expect(updated.day.solarStartTime, '08:25');

    // Cambiar tarifa a 1000 COP/kWh debe recalcular el ahorro sobre consumo de casa
    final withNewTariff = updated.withTariff(1000.0);
    expect(withNewTariff.day.savingsCop, closeTo(2000.0, 0.1));
  });

  test('SolarReading estima autonomía en descarga y carga', () {
    final discharging = SolarReading(
      timestamp: DateTime.now(),
      epochMs: 1700000000000,
      batteryVoltage: 52.0,
      batterySoc: 70.0,
      pvPowerW: 0.0,
      batteryPowerW: -491.0,
      batteryChargeW: 0.0,
      batteryDischargeW: 491.0,
      loadPowerW: 491.0,
      status: SolarSystemStatus.discharging,
      isCritical: false,
      sourceMode: 'LOCAL',
    );
    // (70 - 30) * 49.1 Wh = 1964 Wh / 491 W = 4h 00m
    expect(discharging.estimateAutonomy(threshold: 30.0), '4h 00m hasta 30%');
  });

  test('MqttSolarService intenta failover automático a broker Nube si falla red local', () async {
    final service = MqttSolarService();
    // Usar puertos locales cerrados para verificar que intenta local y luego conmuta a nube
    await service.connect(
      host: '127.0.0.1',
      port: 39881,
      cloudHost: '127.0.0.1',
      cloudPort: 39882,
      cloudUsername: 'u',
      cloudPassword: 'p',
      cloudUseTls: true,
    );

    final diag = service.currentDiagnostics;
    expect(diag.cloudConfigured, isTrue);
    expect(diag.isCloudConnection, isTrue);
    expect(diag.targetHost, '127.0.0.1');
    expect(diag.targetPort, 39882);

    await service.dispose();
  });

  test('BackgroundSolarMonitor filtra lecturas antiguas y respeta cooldown y umbral', () {
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    SolarReading makeReading(double soc, int epochMs) => SolarReading(
          timestamp: DateTime.fromMillisecondsSinceEpoch(epochMs),
          epochMs: epochMs,
          batteryVoltage: 48.0,
          batterySoc: soc,
          pvPowerW: 0.0,
          batteryPowerW: -500.0,
          batteryChargeW: 0.0,
          batteryDischargeW: 500.0,
          loadPowerW: 500.0,
          status: SolarSystemStatus.discharging,
          isCritical: soc < 30.0,
          sourceMode: 'CLOUD',
        );

    // Lectura vieja (> 25 min) no debe disparar falsa alarma
    expect(
      BackgroundSolarMonitor.shouldTriggerBackgroundAlert(
        reading: makeReading(20.0, nowMs - 30 * 60 * 1000),
        threshold: 30.0,
        nowMs: nowMs,
      ),
      isFalse,
    );

    // Lectura fresca bajo el umbral sin cooldown sí dispara
    expect(
      BackgroundSolarMonitor.shouldTriggerBackgroundAlert(
        reading: makeReading(25.0, nowMs - 10 * 1000),
        threshold: 30.0,
        nowMs: nowMs,
      ),
      isTrue,
    );

    // Lectura fresca bajo el umbral dentro del cooldown (5 min) no repite
    expect(
      BackgroundSolarMonitor.shouldTriggerBackgroundAlert(
        reading: makeReading(25.0, nowMs - 10 * 1000),
        threshold: 30.0,
        nowMs: nowMs,
        lastAlertEpochMs: nowMs - 5 * 60 * 1000,
      ),
      isFalse,
    );

    // Lectura fresca sobre el umbral no dispara
    expect(
      BackgroundSolarMonitor.shouldTriggerBackgroundAlert(
        reading: makeReading(40.0, nowMs - 10 * 1000),
        threshold: 30.0,
        nowMs: nowMs,
      ),
      isFalse,
    );

    // En red pública (loadPowerW == 0, batería al 8%) NO debe disparar alertas
    final onPublicGrid = SolarReading(
      timestamp: DateTime.fromMillisecondsSinceEpoch(nowMs),
      epochMs: nowMs,
      batteryVoltage: 50.0,
      batterySoc: 8.0,
      pvPowerW: 0.0,
      batteryPowerW: 0.0,
      batteryChargeW: 0.0,
      batteryDischargeW: 0.0,
      loadPowerW: 0.0,
      status: SolarSystemStatus.idle,
      isCritical: true,
      sourceMode: 'SMARTESS_CLOUD',
    );
    expect(onPublicGrid.shouldTriggerLowBatteryAlert(threshold: 30.0), isFalse);
    expect(
      BackgroundSolarMonitor.shouldTriggerBackgroundAlert(
        reading: onPublicGrid,
        threshold: 30.0,
        nowMs: nowMs,
      ),
      isFalse,
    );

    // Cargando por paneles solares (25% pero carga neta +500 W) NO debe alarmar
    final chargingSolar = SolarReading(
      timestamp: DateTime.fromMillisecondsSinceEpoch(nowMs),
      epochMs: nowMs,
      batteryVoltage: 51.5,
      batterySoc: 25.0,
      pvPowerW: 800.0,
      batteryPowerW: 500.0,
      batteryChargeW: 500.0,
      batteryDischargeW: 0.0,
      loadPowerW: 300.0,
      status: SolarSystemStatus.charging,
      isCritical: false,
      sourceMode: 'SMARTESS_CLOUD',
    );
    expect(chargingSolar.shouldTriggerLowBatteryAlert(threshold: 30.0), isFalse);
  });

  test('SolarPdfReportService genera PDF válido con gráficas y tablas para Día y Semana', () async {
    final now = DateTime.now();
    final midnight = DateTime(now.year, now.month, now.day);
    final timeline = List.generate(12, (i) {
      final t = midnight.add(Duration(hours: i * 2));
      return SolarReading(
        timestamp: t,
        epochMs: t.millisecondsSinceEpoch,
        batteryVoltage: 52.0 + (i % 3) * 0.4,
        batterySoc: 40.0 + i * 4.0,
        pvPowerW: (i >= 3 && i <= 8) ? 1400.0 : 0.0,
        batteryPowerW: (i >= 3 && i <= 8) ? 600.0 : -450.0,
        batteryChargeW: (i >= 3 && i <= 8) ? 600.0 : 0.0,
        batteryDischargeW: (i >= 3 && i <= 8) ? 0.0 : 450.0,
        loadPowerW: 550.0,
        status: (i >= 3 && i <= 8)
            ? SolarSystemStatus.charging
            : SolarSystemStatus.discharging,
        isCritical: false,
        sourceMode: 'SMARTESS_CLOUD',
      );
    });

    final stats = SolarEnergyStatsBundle.fromJson({
      'tariff_cop': 850.0,
      'day': {
        'pv_energy_kwh': 9.3,
        'load_energy_kwh': 8.7,
        'savings_cop': 7395.0,
        'solar_coverage_percent': 100.0,
        'solar_start_time': '08:25',
      },
      'week': {
        'pv_energy_kwh': 65.0,
        'load_energy_kwh': 52.0,
        'savings_cop': 44200.0,
        'solar_coverage_percent': 100.0,
      },
      'month': {
        'pv_energy_kwh': 150.0,
        'load_energy_kwh': 120.0,
        'savings_cop': 102000.0,
        'solar_coverage_percent': 100.0,
      },
      'daily_breakdown': [
        {
          'date_str': '2026-11-21',
          'pv_energy_kwh': 9.0,
          'load_energy_kwh': 6.6,
          'min_soc': 12.0,
          'max_soc': 100.0,
          'solar_coverage_percent': 100.0,
          'savings_cop': 5610.0,
          'solar_start_time': '08:57',
        },
        {
          'date_str': '2026-11-22',
          'pv_energy_kwh': 9.3,
          'load_energy_kwh': 8.7,
          'min_soc': 5.0,
          'max_soc': 98.4,
          'solar_coverage_percent': 100.0,
          'savings_cop': 7395.0,
          'solar_start_time': '10:11',
        },
      ],
    });

    final dayBytes = await SolarPdfReportService.buildPdfBytes(
      periodName: 'Día',
      stats: stats,
      currentReading: timeline.last,
      autonomyText: '6h 15m hasta 30%',
      criticalThreshold: 30.0,
      timeline: timeline,
    );
    expect(dayBytes.length, greaterThan(1500));
    expect(String.fromCharCodes(dayBytes.take(4)), '%PDF');

    final weekBytes = await SolarPdfReportService.buildPdfBytes(
      periodName: 'Semana',
      stats: stats,
      currentReading: timeline.last,
      autonomyText: '6h 15m hasta 30%',
      criticalThreshold: 30.0,
      timeline: timeline,
    );
    expect(weekBytes.length, greaterThan(1500));
    expect(String.fromCharCodes(weekBytes.take(4)), '%PDF');
  });

  test('SolarEnergyStatsBundle calculates surplus energy and potential COP earnings', () {
    final bundle = SolarEnergyStatsBundle.fromJson({
      'tariff_cop': 850.0,
      'day': {
        'pv_energy_kwh': 10.8,
        'load_energy_kwh': 6.4,
        'savings_cop': 5440.0,
        'solar_coverage_percent': 100.0,
      },
      'week': {
        'pv_energy_kwh': 65.6,
        'load_energy_kwh': 51.0,
        'savings_cop': 43350.0,
        'surplus_energy_kwh': 14.6,
        'surplus_value_cop': 12410.0,
        'solar_coverage_percent': 100.0,
      },
      'month': {
        'pv_energy_kwh': 170.0,
        'load_energy_kwh': 180.0,
        'savings_cop': 153000.0,
        'solar_coverage_percent': 94.4,
      },
      'daily_breakdown': [
        {
          'date_str': '2026-12-03',
          'pv_energy_kwh': 10.8,
          'load_energy_kwh': 6.4,
          'min_soc': 16.0,
          'max_soc': 100.0,
          'solar_coverage_percent': 100.0,
          'savings_cop': 5440.0,
        },
      ],
    });

    // Day falls back cleanly to max(0, pv - load) = 4.4 kWh
    expect(bundle.day.effectiveSurplusKwh, closeTo(4.4, 0.001));
    expect(bundle.day.surplusValueWithTariff(850.0), closeTo(3740.0, 0.1));
    expect(bundle.week.effectiveSurplusKwh, closeTo(14.6, 0.001));
    // Deficit day/month clamps surplus to 0.0
    expect(bundle.month.effectiveSurplusKwh, 0.0);

    // Live delta updates real savings and surplus in real time
    final updated = bundle.addLiveDelta(
      deltaPvKwh: 0.6,
      deltaLoadKwh: 0.2,
      tariffCop: 900.0,
    );
    expect(updated.day.loadEnergyKwh, closeTo(6.6, 0.001));
    expect(updated.day.savingsCop, closeTo(5940.0, 0.1));
    expect(updated.day.effectiveSurplusKwh, closeTo(4.8, 0.001));
    expect(updated.day.surplusValueWithTariff(900.0), closeTo(4320.0, 0.1));

    // Tariff change recalculates both real savings and potential surplus earnings
    final retariffed = updated.withTariff(1000.0);
    expect(retariffed.day.savingsCop, closeTo(6600.0, 0.1));
    expect(retariffed.day.surplusValueWithTariff(1000.0), closeTo(4800.0, 0.1));
  });

  test('SolarEnergyStatsBundle filters custom range and last 30 days for PDF', () async {
    final bundle = SolarEnergyStatsBundle.fromJson({
      'tariff_cop': 850.0,
      'day': {
        'pv_energy_kwh': 10.8,
        'load_energy_kwh': 6.4,
        'savings_cop': 5440.0,
        'solar_coverage_percent': 100.0,
      },
      'week': {
        'pv_energy_kwh': 65.6,
        'load_energy_kwh': 51.0,
        'savings_cop': 43350.0,
        'solar_coverage_percent': 100.0,
      },
      'month': {
        'pv_energy_kwh': 27.0,
        'load_energy_kwh': 18.8,
        'savings_cop': 15980.0,
        'solar_coverage_percent': 100.0,
      },
      'daily_breakdown': [
        {
          'date_str': '2026-10-15',
          'pv_energy_kwh': 7.0,
          'load_energy_kwh': 5.0,
          'min_soc': 12.0,
          'max_soc': 95.0,
          'solar_coverage_percent': 100.0,
          'savings_cop': 4250.0,
        },
        {
          'date_str': '2026-11-18',
          'pv_energy_kwh': 7.5,
          'load_energy_kwh': 5.7,
          'min_soc': 15.0,
          'max_soc': 98.0,
          'solar_coverage_percent': 100.0,
          'savings_cop': 4845.0,
        },
        {
          'date_str': '2026-12-03',
          'pv_energy_kwh': 10.8,
          'load_energy_kwh': 6.4,
          'min_soc': 16.0,
          'max_soc': 100.0,
          'solar_coverage_percent': 100.0,
          'savings_cop': 5440.0,
        },
      ],
    });

    final last30 = bundle.last30Days(referenceNow: DateTime(2026, 12, 3));
    expect(last30.days.length, 2); // Excludes 2026-10-15 (>30 days ago)
    expect(last30.stats.pvEnergyKwh, closeTo(18.3, 0.001));
    expect(last30.stats.loadEnergyKwh, closeTo(12.1, 0.001));
    expect(last30.stats.effectiveSurplusKwh, closeTo(6.2, 0.001));

    final custom = bundle.statsForDateRange(
      start: DateTime(2026, 10, 1),
      end: DateTime(2026, 11, 30),
      label: '01/10/2026 - 30/11/2026',
      referenceNow: DateTime(2026, 12, 3),
    );
    expect(custom.days.length, 2);
    expect(custom.stats.pvEnergyKwh, closeTo(14.5, 0.001));
    expect(custom.stats.loadEnergyKwh, closeTo(10.7, 0.001));

    final pdfBytes = await SolarPdfReportService.buildPdfBytes(
      periodName: '01/10/2026 - 30/11/2026',
      stats: bundle,
      currentReading: null,
      autonomyText: '8h 00m hasta 30%',
      criticalThreshold: 30.0,
      timeline: const [],
      customPeriodStat: custom.stats,
      customDays: custom.days,
    );
    expect(pdfBytes.length, greaterThan(1500));
    expect(String.fromCharCodes(pdfBytes.take(4)), '%PDF');
  });

  test('AppUpdateService detects newer release versions accurately', () {
    final release = AppUpdateRelease.fromJson({
      'version_code': 5,
      'version_name': '1.2.0',
      'apk_url':
          'https://raw.githubusercontent.com/Federman9929/Dashboard_Solar/main/Monitor_Solar_Familiar.apk',
      'release_notes': 'Mejoras',
    });

    expect(AppUpdateService.isUpdateAvailable(release, 4), isTrue);
    expect(AppUpdateService.isUpdateAvailable(release, 5), isFalse);
    expect(AppUpdateService.isUpdateAvailable(release, 6), isFalse);

    const invalidUrlRelease = AppUpdateRelease(
      versionCode: 99,
      versionName: '9.9.0',
      apkUrl: '',
    );
    expect(AppUpdateService.isUpdateAvailable(invalidUrlRelease, 1), isFalse);
  });

  test('SolarReading parses stale cloud indicator safely', () {
    final stale = SolarReading.fromJson({
      'epoch_ms': DateTime.now().millisecondsSinceEpoch,
      'battery_voltage': 54.2,
      'battery_soc': 98.9,
      'pv_power_w': 858.4,
      'battery_power_w': -770.1,
      'load_power_w': 1456.5,
      'status': 'descargando',
      'is_critical': false,
      'source_mode': 'SMARTESS_CLOUD',
      'is_stale': true,
      'data_age_seconds': 3600,
    });
    expect(stale.isStale, isTrue);
    expect(stale.dataAgeSeconds, 3600);

    final fresh = SolarReading.fromJson({
      'epoch_ms': DateTime.now().millisecondsSinceEpoch,
      'battery_voltage': 52.0,
      'battery_soc': 70.0,
      'pv_power_w': 500.0,
      'battery_power_w': 100.0,
      'load_power_w': 400.0,
    });
    expect(fresh.isStale, isFalse);
    expect(fresh.dataAgeSeconds, 0);
  });
}
