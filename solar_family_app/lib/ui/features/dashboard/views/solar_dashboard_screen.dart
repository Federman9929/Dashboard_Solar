import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:solar_family_monitor/data/services/app_update_service.dart';
import 'package:solar_family_monitor/data/services/background_solar_worker.dart';
import 'package:solar_family_monitor/data/services/mqtt_solar_service.dart';
import 'package:solar_family_monitor/domain/models/battery_alert_mode.dart';
import 'package:solar_family_monitor/domain/models/solar_reading.dart';
import 'package:solar_family_monitor/ui/features/dashboard/view_models/solar_dashboard_view_model.dart';
import 'widgets/interactive_solar_chart.dart';
import 'widgets/solar_reports_view.dart';

class SolarDashboardScreen extends StatefulWidget {
  const SolarDashboardScreen({super.key, required this.viewModel});

  final SolarDashboardViewModel viewModel;

  @override
  State<SolarDashboardScreen> createState() => _SolarDashboardScreenState();
}

class _SolarDashboardScreenState extends State<SolarDashboardScreen>
    with WidgetsBindingObserver {
  SolarDashboardViewModel get viewModel => widget.viewModel;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      Timer(const Duration(seconds: 2), () {
        if (mounted) {
          unawaited(AppUpdateService.checkAndInstallUpdate(context));
        }
      });
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) {
      unawaited(AppUpdateService.checkAndInstallUpdate(context));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: viewModel,
      builder: (context, _) {
        final reading = viewModel.currentReading;
        final criticalAlert = viewModel.activeCriticalAlert;
        final threshold = viewModel.criticalSocThreshold;
        final selectedChart = viewModel.selectedChartIndex;

        return Scaffold(
          backgroundColor: const Color(0xFF0B101B),
          appBar: AppBar(
            backgroundColor: const Color(0xFF111927),
            elevation: 0,
            titleSpacing: 12,
            title: Row(
              children: [
                const Icon(
                  Icons.wb_sunny_rounded,
                  color: Color(0xFFFFB300),
                  size: 20,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'Monitor Solar',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: 16,
                    ),
                  ),
                ),
                _buildConnectionBadge(
                  context: context,
                  status: viewModel.connectionStatus,
                  demoMode: viewModel.demoMode,
                  diagnostics: viewModel.diagnostics,
                ),
              ],
            ),
            actions: [
              IconButton(
                tooltip: viewModel.alertMode == BatteryAlertMode.immediateAlarm
                    ? 'Probar Alarma Inmediata (<${threshold.toStringAsFixed(0)}%)'
                    : 'Probar Notificación Simple (<${threshold.toStringAsFixed(0)}%)',
                icon: Icon(
                  viewModel.alertMode == BatteryAlertMode.immediateAlarm
                      ? Icons.notification_important_rounded
                      : Icons.notifications_active_outlined,
                  color: viewModel.alertMode == BatteryAlertMode.immediateAlarm
                      ? const Color(0xFFFF5252)
                      : const Color(0xFFFFB300),
                ),
                onPressed: viewModel.triggerTestCriticalAlert,
              ),
              IconButton(
                tooltip: 'Configurar Broker MacBook / Alertas',
                icon: const Icon(Icons.settings_rounded, color: Colors.white70),
                onPressed: () => _openSettingsSheet(context),
              ),
            ],
          ),
          body: SafeArea(
            child: Column(
              children: [
                if (criticalAlert != null)
                  _buildSimpleAlertBanner(criticalAlert, threshold),

                if (reading != null && reading.isStale)
                  _buildStaleDataBanner(reading),

                if (reading != null)
                  _buildPersistentNotificationPreviewBar(reading, threshold),

                Expanded(
                  child: SingleChildScrollView(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (reading != null) ...[
                          _buildPrimaryTelemetryGrid(reading, threshold),
                          const SizedBox(height: 12),
                          _buildThresholdSetpointCard(threshold),
                          const SizedBox(height: 16),
                        ],

                        // Renderizar ÚNICAMENTE la gráfica seleccionada para
                        // reducir el consumo de CPU/GPU en un 70% y evitar calentamiento
                        RepaintBoundary(
                          child: _buildSelectedChart(
                            selectedIndex: selectedChart,
                            threshold: threshold,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          bottomNavigationBar: _buildMinimalIconChartSelector(selectedChart),
        );
      },
    );
  }

  /// Renderiza únicamente 1 gráfica o informe activo según el ícono seleccionado abajo:
  /// 0 = Batería (%), 1 = Generación PV (W), 2 = Carga Casa (W), 3 = Informe y Ahorro
  Widget _buildSelectedChart({
    required int selectedIndex,
    required double threshold,
  }) {
    if (selectedIndex == 3) {
      return SolarReportsView(
        viewModel: viewModel,
        currentReading: viewModel.currentReading,
      );
    }

    final timeline = viewModel.unifiedTimeline;
    switch (selectedIndex) {
      case 0:
        return InteractiveSolarChart(
          key: const ValueKey('chart_battery'),
          title: 'Nivel de Batería (SOC %)',
          subtitle:
              'Umbral de aviso configurado en ${threshold.toStringAsFixed(0)}%',
          unit: '%',
          readings: timeline,
          valueSelector: (r) => r.batterySoc,
          lineColor: const Color(0xFF00E676),
          gradientColor: const Color(0xFF00C853),
          minY: 0,
          maxY: 100,
          thresholdY: threshold,
          thresholdLabel: 'Umbral ${threshold.toStringAsFixed(0)}%',
          initialRangeIndex: 5, // 24h por defecto en batería
        );
      case 1:
        return InteractiveSolarChart(
          key: const ValueKey('chart_pv'),
          title: 'Generación Solar PV (W)',
          subtitle: 'Potencia entregada por los paneles solares',
          unit: 'W',
          readings: timeline,
          valueSelector: (r) => r.pvPowerW,
          lineColor: const Color(0xFFFFB300),
          gradientColor: const Color(0xFFFF8F00),
          minY: 0,
          initialRangeIndex: 1, // 10m por defecto en PV
        );
      case 2:
      default:
        return InteractiveSolarChart(
          key: const ValueKey('chart_load'),
          title: 'Carga / Consumo de la Casa (W)',
          subtitle: 'Potencia consumida por el hogar',
          unit: 'W',
          readings: timeline,
          valueSelector: (r) => r.loadPowerW,
          lineColor: const Color(0xFF40C4FF),
          gradientColor: const Color(0xFF00B0FF),
          minY: 0,
          initialRangeIndex: 1, // 10m por defecto en Consumo
        );
    }
  }

  /// Selector inferior minimalista: SOLO ÍCONOS (sin texto)
  /// [Batería] • [Paneles PV] • [Carga Casa] • [Informe y Ahorro]
  Widget _buildMinimalIconChartSelector(int selectedIndex) {
    return Container(
      decoration: const BoxDecoration(
        color: Color(0xFF111927),
        border: Border(
          top: BorderSide(color: Colors.white12, width: 1),
        ),
      ),
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 16),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceEvenly,
            children: [
              _buildChartIconButton(
                index: 0,
                selectedIndex: selectedIndex,
                icon: Icons.battery_charging_full_rounded,
                activeColor: const Color(0xFF00E676),
              ),
              _buildChartIconButton(
                index: 1,
                selectedIndex: selectedIndex,
                icon: Icons.wb_sunny_rounded,
                activeColor: const Color(0xFFFFB300),
              ),
              _buildChartIconButton(
                index: 2,
                selectedIndex: selectedIndex,
                icon: Icons.home_rounded,
                activeColor: const Color(0xFF40C4FF),
              ),
              _buildChartIconButton(
                index: 3,
                selectedIndex: selectedIndex,
                icon: Icons.description_rounded,
                activeColor: const Color(0xFFB388FF),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildChartIconButton({
    required int index,
    required int selectedIndex,
    required IconData icon,
    required Color activeColor,
  }) {
    final isSelected = index == selectedIndex;
    return InkWell(
      onTap: () => viewModel.selectChart(index),
      borderRadius: BorderRadius.circular(16),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 10),
        decoration: BoxDecoration(
          color: isSelected
              ? activeColor.withOpacity(0.18)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(
            color: isSelected
                ? activeColor.withOpacity(0.6)
                : Colors.transparent,
            width: 1.2,
          ),
        ),
        child: Icon(
          icon,
          size: 26,
          color: isSelected ? activeColor : Colors.white38,
        ),
      ),
    );
  }

  /// Botón interactivo de estado de conexión: al tocarlo abre la ventana
  /// de diagnóstico paso a paso para saber exactamente en qué paso va.
  Widget _buildConnectionBadge({
    required BuildContext context,
    required MqttConnectionStateStatus status,
    required bool demoMode,
    required MqttDiagnosticsSnapshot diagnostics,
  }) {
    final (String label, Color color) = demoMode
        ? ('MODO DEMO', const Color(0xFF448AFF))
        : switch (status) {
            MqttConnectionStateStatus.connected => !diagnostics.isServerLive
                ? ('SERVIDOR OFF', const Color(0xFFFFB300))
                : diagnostics.isCloudConnection
                    ? ('EN LÍNEA • NUBE', const Color(0xFF40C4FF))
                    : ('EN LÍNEA (1s)', const Color(0xFF00E676)),
            MqttConnectionStateStatus.connecting ||
            MqttConnectionStateStatus.reconnecting =>
              (
                'PASO ${diagnostics.currentStepIndex}/5...',
                const Color(0xFFFFB300)
              ),
            MqttConnectionStateStatus.disconnected => (
                'SIN RED',
                const Color(0xFFFF5252)
              ),
          };

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () => _openConnectionDiagnosticsDialog(context),
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: color.withOpacity(0.15),
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: color.withOpacity(0.7)),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              Text(
                label,
                style: TextStyle(
                  color: color,
                  fontSize: 10,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.info_outline_rounded,
                size: 13,
                color: color,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Ventana emergente en vivo que desglosa todas las conexiones y muestra
  /// en qué paso exacto va si está reconectando o dónde ocurrió un fallo.
  void _openConnectionDiagnosticsDialog(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) {
        return ListenableBuilder(
          listenable: viewModel,
          builder: (ctx, _) {
            final diag = viewModel.diagnostics;
            final isDemo = viewModel.demoMode;
            final lastRxStr = diag.lastPacketTime != null
                ? '${diag.lastPacketTime!.hour.toString().padLeft(2, '0')}:'
                    '${diag.lastPacketTime!.minute.toString().padLeft(2, '0')}:'
                    '${diag.lastPacketTime!.second.toString().padLeft(2, '0')}'
                : 'Ninguno aún';

            return AlertDialog(
              backgroundColor: const Color(0xFF141D2E),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(20),
                side: const BorderSide(color: Colors.white12),
              ),
              titlePadding: const EdgeInsets.fromLTRB(20, 18, 20, 8),
              contentPadding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
              title: Row(
                children: [
                  const Icon(
                    Icons.hub_rounded,
                    color: Color(0xFF40C4FF),
                    size: 22,
                  ),
                  const SizedBox(width: 10),
                  const Expanded(
                    child: Text(
                      'Diagnóstico de Conexión',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, color: Colors.white54, size: 20),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(),
                    onPressed: () => Navigator.of(ctx).pop(),
                  ),
                ],
              ),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: const Color(0xFF0E1522),
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: Colors.white10),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            isDemo
                                ? 'Modo actual: Simulador Local en Celular'
                                : 'Ruta (${diag.isCloudConnection ? 'Nube TLS' : 'Local'}): ${diag.targetHost}:${diag.targetPort}',
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Paquetes 1s recibidos: ${diag.packetsReceived}  •  Último: $lastRxStr',
                            style: const TextStyle(
                              color: Colors.white70,
                              fontSize: 11,
                            ),
                          ),
                          if (diag.reconnectAttempt > 0 && !isDemo) ...[
                            const SizedBox(height: 2),
                            Text(
                              'Intentos de reconexión: #${diag.reconnectAttempt}',
                              style: const TextStyle(
                                color: Color(0xFFFFB300),
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 12),

                    // Lista de los 5 pasos de conexión en tiempo real
                    ...diag.steps.map(_buildDiagnosticStepTile),

                    if (diag.lastError != null && !isDemo) ...[
                      const SizedBox(height: 10),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: const Color(0xFFFF5252).withOpacity(0.12),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(
                            color: const Color(0xFFFF5252).withOpacity(0.5),
                          ),
                        ),
                        child: Text(
                          '⚠️ Causa detectada:\n${diag.lastError}',
                          style: const TextStyle(
                            color: Color(0xFFFF8A80),
                            fontSize: 11,
                            height: 1.35,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              actionsPadding: const EdgeInsets.fromLTRB(16, 0, 16, 14),
              actions: [
                TextButton.icon(
                  onPressed: () {
                    Navigator.of(ctx).pop();
                    _openSettingsSheet(context);
                  },
                  icon: const Icon(Icons.settings_rounded, size: 16),
                  label: const Text('Cambiar IP'),
                  style: TextButton.styleFrom(
                    foregroundColor: Colors.white70,
                  ),
                ),
                ElevatedButton.icon(
                  onPressed: () => viewModel.retryConnectionNow(),
                  icon: const Icon(Icons.refresh_rounded, size: 16),
                  label: const Text('Reintentar Ahora'),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: const Color(0xFF00E676),
                    foregroundColor: Colors.black,
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildDiagnosticStepTile(ConnectionStepInfo step) {
    final (IconData icon, Color color) = switch (step.state) {
      DiagnosticStepState.completed => (
          Icons.check_circle_rounded,
          const Color(0xFF00E676)
        ),
      DiagnosticStepState.inProgress => (
          Icons.sync_rounded,
          const Color(0xFFFFB300)
        ),
      DiagnosticStepState.failed => (
          Icons.error_rounded,
          const Color(0xFFFF5252)
        ),
      DiagnosticStepState.pending => (
          Icons.radio_button_unchecked_rounded,
          Colors.white24
        ),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 5),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, color: color, size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  step.title,
                  style: TextStyle(
                    color: step.state == DiagnosticStepState.pending
                        ? Colors.white54
                        : Colors.white,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  step.detail,
                  style: TextStyle(
                    color: step.state == DiagnosticStepState.failed
                        ? const Color(0xFFFF8A80)
                        : Colors.white60,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStaleDataBanner(SolarReading reading) {
    final int minsTotal = (reading.dataAgeSeconds / 60).round().clamp(1, 9999);
    final int hrs = minsTotal ~/ 60;
    final int mins = minsTotal % 60;
    final String ageLabel =
        hrs > 0 ? '${hrs}h ${mins.toString().padLeft(2, '0')}m' : '$minsTotal min';
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: const BoxDecoration(
        color: Color(0xFF2D220D),
        border: Border(
          bottom: BorderSide(color: Color(0xFFFFB300), width: 1.0),
        ),
      ),
      child: Row(
        children: [
          const Icon(
            Icons.cloud_off_rounded,
            color: Color(0xFFFFB300),
            size: 18,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              'Nube SmartESS sin actualizar hace $ageLabel • Mostrando último dato real sin sumar energía falsa.',
              style: const TextStyle(
                color: Color(0xFFFFE082),
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSimpleAlertBanner(SolarReading alertReading, double threshold) {
    final isAlarm = viewModel.alertMode == BatteryAlertMode.immediateAlarm;
    final accentColor =
        isAlarm ? const Color(0xFFFF1744) : const Color(0xFFFFB300);

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
      decoration: BoxDecoration(
        color: isAlarm ? const Color(0xFF381216) : const Color(0xFF2C221E),
        border: Border(
          bottom: BorderSide(
            color: accentColor.withOpacity(0.7),
            width: isAlarm ? 1.5 : 1.0,
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(
            isAlarm
                ? Icons.warning_amber_rounded
                : Icons.notifications_active_outlined,
            color: accentColor,
            size: 24,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  isAlarm
                      ? '🚨 ¡ALARMA: BATERÍA AL ${alertReading.batterySoc.toStringAsFixed(1)}%!'
                      : 'Aviso: Batería en ${alertReading.batterySoc.toStringAsFixed(1)}% (Umbral: ${threshold.toStringAsFixed(0)}%)',
                  style: const TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
                Text(
                  'Voltaje: ${alertReading.batteryVoltage.toStringAsFixed(1)}V • Consumo: ${alertReading.loadPowerW.toStringAsFixed(0)}W',
                  style: const TextStyle(
                    color: Colors.white70,
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: accentColor,
              foregroundColor: isAlarm ? Colors.white : Colors.black,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(8),
              ),
            ),
            onPressed: viewModel.silenceCriticalAlert,
            child: Text(
              isAlarm ? 'SILENCIAR' : 'OK',
              style: const TextStyle(fontWeight: FontWeight.bold, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPersistentNotificationPreviewBar(
    SolarReading reading,
    double threshold,
  ) {
    final isGreen = reading.isHealthyForThreshold(threshold);
    final indicatorColor =
        isGreen ? const Color(0xFF00E676) : const Color(0xFFFF1744);
    final timeStr =
        '${reading.timestamp.hour.toString().padLeft(2, '0')}:'
        '${reading.timestamp.minute.toString().padLeft(2, '0')}:'
        '${reading.timestamp.second.toString().padLeft(2, '0')}';

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      decoration: BoxDecoration(
        color: const Color(0xFF141C2B),
        border: Border(
          bottom: BorderSide(color: indicatorColor.withOpacity(0.4), width: 1),
        ),
      ),
      child: Row(
        children: [
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: indicatorColor,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '${reading.batterySoc.toStringAsFixed(1)}% • ${reading.status.displayName.toUpperCase()} (${reading.batteryVoltage.toStringAsFixed(2)}V)',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          Text(
            '⏱ $timeStr',
            style: const TextStyle(
              color: Colors.white54,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPrimaryTelemetryGrid(SolarReading reading, double threshold) {
    final isGreen = reading.isHealthyForThreshold(threshold);
    final statusColor =
        isGreen ? const Color(0xFF00E676) : const Color(0xFFFF5252);

    final cleanSource = reading.sourceMode.contains('Casa_Falla')
        ? 'Casa_Falla (1s)'
        : reading.sourceMode;

    return Column(
      children: [
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _buildMetricCard(
                  title: 'BATERÍA (SOC)',
                  value: '${reading.batterySoc.toStringAsFixed(1)}%',
                  subtitle:
                      'Voltaje: ${reading.batteryVoltage.toStringAsFixed(2)} V',
                  icon: Icons.battery_charging_full_rounded,
                  accentColor: statusColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildMetricCard(
                  title: 'PANELES SOLARES',
                  value: '${reading.pvPowerW.toStringAsFixed(1)} W',
                  subtitle: 'Generación PV actual',
                  icon: Icons.solar_power_rounded,
                  accentColor: const Color(0xFFFFB300),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _buildMetricCard(
                  title: 'FLUJO DE BATERÍA',
                  value: reading.status == SolarSystemStatus.charging
                      ? '+${reading.batteryChargeW.toStringAsFixed(1)} W'
                      : reading.status == SolarSystemStatus.discharging
                          ? '-${reading.batteryDischargeW.toStringAsFixed(1)} W'
                          : '0.0 W',
                  subtitle: 'Estado: ${reading.status.displayName}',
                  icon: reading.status == SolarSystemStatus.charging
                      ? Icons.trending_up_rounded
                      : Icons.trending_down_rounded,
                  accentColor: statusColor,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _buildMetricCard(
                  title: 'CONSUMO HOGAR',
                  value: '${reading.loadPowerW.toStringAsFixed(1)} W',
                  subtitle: 'Fuente: $cleanSource',
                  icon: Icons.home_rounded,
                  accentColor: const Color(0xFF40C4FF),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMetricCard({
    required String title,
    required String value,
    required String subtitle,
    required IconData icon,
    required Color accentColor,
  }) {
    return Container(
      height: 112,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      decoration: BoxDecoration(
        color: const Color(0xFF161F30),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: accentColor.withOpacity(0.3)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Row(
            children: [
              Icon(icon, color: accentColor, size: 19),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white60,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              value,
              maxLines: 1,
              style: TextStyle(
                color: accentColor,
                fontSize: 25,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          Text(
            subtitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              color: Colors.white70,
              fontSize: 12,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildThresholdSetpointCard(double threshold) {
    final alertMode = viewModel.alertMode;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF161F30),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: Colors.white12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.tune_rounded,
                color: Color(0xFFFFB300),
                size: 18,
              ),
              const SizedBox(width: 8),
              const Expanded(
                child: Text(
                  'Aviso de Batería',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              _buildSetpointStepButton(
                label: '-5%',
                onTap: () => viewModel.updateCriticalThreshold(
                  (threshold - 5).clamp(5.0, 95.0),
                ),
              ),
              const SizedBox(width: 6),
              _buildSetpointStepButton(
                label: '-1%',
                onTap: () => viewModel.updateCriticalThreshold(
                  (threshold - 1).clamp(5.0, 95.0),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 10),
                child: Text(
                  '${threshold.toStringAsFixed(0)}%',
                  style: const TextStyle(
                    color: Color(0xFFFFB300),
                    fontSize: 16,
                    fontWeight: FontWeight.w900,
                  ),
                ),
              ),
              _buildSetpointStepButton(
                label: '+1%',
                onTap: () => viewModel.updateCriticalThreshold(
                  (threshold + 1).clamp(5.0, 95.0),
                ),
              ),
              const SizedBox(width: 6),
              _buildSetpointStepButton(
                label: '+5%',
                onTap: () => viewModel.updateCriticalThreshold(
                  (threshold + 5).clamp(5.0, 95.0),
                ),
              ),
            ],
          ),
          SliderTheme(
            data: SliderThemeData(
              trackHeight: 4,
              activeTrackColor: const Color(0xFFFFB300),
              inactiveTrackColor: Colors.white12,
              thumbColor: const Color(0xFFFFB300),
              overlayColor: const Color(0xFFFFB300).withOpacity(0.15),
            ),
            child: Slider(
              value: threshold.clamp(5.0, 95.0),
              min: 5.0,
              max: 95.0,
              divisions: 90,
              label: '${threshold.toStringAsFixed(0)}%',
              onChanged: (val) =>
                  viewModel.updateCriticalThreshold(val.roundToDouble()),
            ),
          ),
          const SizedBox(height: 6),
          const Divider(color: Colors.white12, height: 1),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _buildAlertModeOptionTile(
                  isSelected: alertMode == BatteryAlertMode.simpleNotification,
                  icon: Icons.notifications_active_outlined,
                  title: 'Silenciosa',
                  subtitle: 'Notificación simple',
                  accentColor: const Color(0xFFFFB300),
                  onTap: () => viewModel.updateAlertMode(
                    BatteryAlertMode.simpleNotification,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _buildAlertModeOptionTile(
                  isSelected: alertMode == BatteryAlertMode.immediateAlarm,
                  icon: Icons.notification_important_rounded,
                  title: 'Alarma',
                  subtitle: 'Alarma inmediata',
                  accentColor: const Color(0xFFFF5252),
                  onTap: () => viewModel.updateAlertMode(
                    BatteryAlertMode.immediateAlarm,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAlertModeOptionTile({
    required bool isSelected,
    required IconData icon,
    required String title,
    required String subtitle,
    required Color accentColor,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected
              ? accentColor.withOpacity(0.16)
              : Colors.white.withOpacity(0.04),
          borderRadius: BorderRadius.circular(10),
          border: Border.all(
            color: isSelected ? accentColor : Colors.white12,
            width: isSelected ? 1.5 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Icon(
              icon,
              size: 20,
              color: isSelected ? accentColor : Colors.white60,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isSelected ? Colors.white : Colors.white70,
                      fontSize: 11,
                      fontWeight:
                          isSelected ? FontWeight.w800 : FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: isSelected ? accentColor : Colors.white38,
                      fontSize: 9,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ),
            ),
            if (isSelected)
              Icon(
                Icons.check_circle_rounded,
                size: 14,
                color: accentColor,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSetpointStepButton({
    required String label,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(8),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: Colors.white.withOpacity(0.08),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.white24),
        ),
        child: Text(
          label,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 11,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }

  void _openSettingsSheet(BuildContext context) {
    final hostCtrl = TextEditingController(text: viewModel.brokerHost);
    final portCtrl =
        TextEditingController(text: viewModel.brokerPort.toString());
    final cloudHostCtrl = TextEditingController(text: viewModel.cloudHost);
    final cloudPortCtrl =
        TextEditingController(text: viewModel.cloudPort.toString());
    final cloudUserCtrl = TextEditingController(text: viewModel.cloudUsername);
    final cloudPassCtrl = TextEditingController(text: viewModel.cloudPassword);
    final tgTokenCtrl = TextEditingController(text: viewModel.telegramBotToken);
    final tgChatCtrl = TextEditingController(text: viewModel.telegramChatId);
    final tariffCtrl =
        TextEditingController(text: viewModel.kwhTariffCop.toStringAsFixed(0));
    final reportPhoneCtrl =
        TextEditingController(text: viewModel.weeklyReportPhone);
    bool demoMode = viewModel.demoMode;
    bool cloudUseTls = viewModel.cloudUseTls;
    double threshold = viewModel.criticalSocThreshold;
    BatteryAlertMode alertMode = viewModel.alertMode;

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF161F30),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setSheetState) {
            return Padding(
              padding: EdgeInsets.only(
                left: 20,
                right: 20,
                top: 20,
                bottom: MediaQuery.of(ctx).viewInsets.bottom + 24,
              ),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Configuración',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'Aviso de batería:',
                          style: TextStyle(color: Colors.white, fontSize: 14),
                        ),
                        Text(
                          '${threshold.toStringAsFixed(0)}%',
                          style: const TextStyle(
                            color: Color(0xFFFFB300),
                            fontSize: 16,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    Slider(
                      value: threshold.clamp(5.0, 95.0),
                      min: 5.0,
                      max: 95.0,
                      divisions: 90,
                      activeColor: const Color(0xFFFFB300),
                      label: '${threshold.toStringAsFixed(0)}%',
                      onChanged: (val) =>
                          setSheetState(() => threshold = val.roundToDouble()),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: _buildAlertModeOptionTile(
                            isSelected:
                                alertMode == BatteryAlertMode.simpleNotification,
                            icon: Icons.notifications_active_outlined,
                            title: 'Silenciosa',
                            subtitle: 'Notificación simple',
                            accentColor: const Color(0xFFFFB300),
                            onTap: () => setSheetState(
                              () => alertMode =
                                  BatteryAlertMode.simpleNotification,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: _buildAlertModeOptionTile(
                            isSelected:
                                alertMode == BatteryAlertMode.immediateAlarm,
                            icon: Icons.notification_important_rounded,
                            title: 'Alarma',
                            subtitle: 'Alarma inmediata',
                            accentColor: const Color(0xFFFF5252),
                            onTap: () => setSheetState(
                              () => alertMode =
                                  BatteryAlertMode.immediateAlarm,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    const _BackgroundAlertReliabilityPanel(),
                    const Divider(color: Colors.white12, height: 24),
                    const Text(
                      'Ahorro e Informes Semanales',
                      style: TextStyle(
                        color: Color(0xFF00E676),
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: tariffCtrl,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'Valor del kWh (\$ COP)',
                        hintText: 'Ej: 850',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: reportPhoneCtrl,
                      keyboardType: TextInputType.phone,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'Teléfono / Chat ID para Reporte Dominical (8 PM)',
                        hintText: '+573001234567 o chat_id Telegram',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const Divider(color: Colors.white12, height: 24),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Modo Simulador Local',
                        style: TextStyle(color: Colors.white, fontSize: 14),
                      ),
                      value: demoMode,
                      activeColor: const Color(0xFF00E676),
                      onChanged: (val) => setSheetState(() => demoMode = val),
                    ),
                    const Divider(color: Colors.white12),
                    TextField(
                      controller: hostCtrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'IP Local MacBook (MQTT)',
                        hintText: '192.168.0.224',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: portCtrl,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'Puerto MQTT Local',
                        hintText: '1883',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const Divider(color: Colors.white12, height: 24),
                    const Text(
                      'Conexión Remota (Otro router / Fuera de casa)',
                      style: TextStyle(
                        color: Color(0xFF40C4FF),
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          flex: 3,
                          child: TextField(
                            controller: cloudHostCtrl,
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              labelText: 'Broker Nube (HiveMQ / EMQX)',
                              hintText: 'xxxx.s1.eu.hivemq.cloud',
                              labelStyle: TextStyle(color: Colors.white70),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          flex: 1,
                          child: TextField(
                            controller: cloudPortCtrl,
                            keyboardType: TextInputType.number,
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              labelText: 'Puerto',
                              hintText: '8883',
                              labelStyle: TextStyle(color: Colors.white70),
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: cloudUserCtrl,
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              labelText: 'Usuario Nube',
                              labelStyle: TextStyle(color: Colors.white70),
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: TextField(
                            controller: cloudPassCtrl,
                            obscureText: true,
                            style: const TextStyle(color: Colors.white),
                            decoration: const InputDecoration(
                              labelText: 'Contraseña Nube',
                              labelStyle: TextStyle(color: Colors.white70),
                            ),
                          ),
                        ),
                      ],
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        'Cifrado TLS (puerto 8883)',
                        style: TextStyle(color: Colors.white70, fontSize: 13),
                      ),
                      value: cloudUseTls,
                      activeColor: const Color(0xFF40C4FF),
                      onChanged: (val) =>
                          setSheetState(() => cloudUseTls = val),
                    ),
                    const Divider(color: Colors.white12, height: 16),
                    TextField(
                      controller: tgTokenCtrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'Telegram Bot Token (Opcional)',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: tgChatCtrl,
                      style: const TextStyle(color: Colors.white),
                      decoration: const InputDecoration(
                        labelText: 'Telegram Chat ID (Opcional)',
                        labelStyle: TextStyle(color: Colors.white70),
                      ),
                    ),
                    const SizedBox(height: 20),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton.icon(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF00E676),
                          foregroundColor: Colors.black,
                          padding: const EdgeInsets.symmetric(vertical: 14),
                        ),
                        onPressed: () {
                          viewModel.saveSettings(
                            host: hostCtrl.text,
                            port: int.tryParse(portCtrl.text) ?? 1883,
                            telegramToken: tgTokenCtrl.text,
                            telegramChatId: tgChatCtrl.text,
                            demoMode: demoMode,
                            criticalThreshold: threshold,
                            alertMode: alertMode,
                            kwhTariffCop:
                                double.tryParse(tariffCtrl.text) ?? 850.0,
                            weeklyReportPhone: reportPhoneCtrl.text,
                            cloudHost: cloudHostCtrl.text,
                            cloudPort: int.tryParse(cloudPortCtrl.text) ?? 8883,
                            cloudUsername: cloudUserCtrl.text,
                            cloudPassword: cloudPassCtrl.text,
                            cloudUseTls: cloudUseTls,
                          );
                          Navigator.of(ctx).pop();
                        },
                        icon: const Icon(Icons.save_rounded),
                        label: const Text(
                          'GUARDAR Y CONECTAR',
                          style: TextStyle(fontWeight: FontWeight.w900),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _BackgroundAlertReliabilityPanel extends StatefulWidget {
  const _BackgroundAlertReliabilityPanel();

  @override
  State<_BackgroundAlertReliabilityPanel> createState() =>
      _BackgroundAlertReliabilityPanelState();
}

class _BackgroundAlertReliabilityPanelState
    extends State<_BackgroundAlertReliabilityPanel> {
  bool? _ignoringBatteryOpt;
  String _lastCheckText = 'Sin registros aún';
  String _installedVersion = 'v1.1.0';
  String? _testNotice;

  @override
  void initState() {
    super.initState();
    _loadStatus();
  }

  Future<void> _loadStatus() async {
    final ignoring =
        await BackgroundSolarMonitor.isIgnoringBatteryOptimizations();
    final versionInfo = await AppUpdateService.getInstalledVersion();
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final ms = prefs.getInt(BackgroundSolarMonitor.prefBgLastCheckMs);
    final status =
        prefs.getString(BackgroundSolarMonitor.prefBgLastCheckStatus);

    String formatted = 'Pendiente de primer ciclo (~15m)';
    if (ms != null && status != null) {
      final dt = DateTime.fromMillisecondsSinceEpoch(ms);
      final hh = dt.hour.toString().padLeft(2, '0');
      final mm = dt.minute.toString().padLeft(2, '0');
      formatted = '$hh:$mm • $status';
    }

    if (!mounted) return;
    setState(() {
      _ignoringBatteryOpt = ignoring;
      _installedVersion = 'v${versionInfo.versionName}';
      _lastCheckText = formatted;
    });
  }

  @override
  Widget build(BuildContext context) {
    final isExempt = _ignoringBatteryOpt ?? true;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: const Color(0xFF0E1522),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: isExempt
              ? const Color(0xFF00E676).withValues(alpha: 0.3)
              : const Color(0xFFFFB300).withValues(alpha: 0.5),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '2.º plano: $_lastCheckText',
            style: const TextStyle(color: Colors.white70, fontSize: 11),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: isExempt
                        ? const Color(0xFF00E676)
                        : const Color(0xFFFFB300),
                    side: BorderSide(
                      color: isExempt
                          ? const Color(0xFF00E676).withValues(alpha: 0.45)
                          : const Color(0xFFFFB300),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: () async {
                    await BackgroundSolarMonitor
                        .requestIgnoreBatteryOptimizations();
                    await Future<void>.delayed(
                      const Duration(milliseconds: 600),
                    );
                    await _loadStatus();
                  },
                  icon: Icon(
                    isExempt
                        ? Icons.verified_user_rounded
                        : Icons.battery_saver_rounded,
                    size: 15,
                  ),
                  label: Text(
                    isExempt ? 'Sin ahorro ✓' : 'Permitir 2.º plano',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: const Color(0xFF40C4FF),
                    side: BorderSide(
                      color: const Color(0xFF40C4FF).withValues(alpha: 0.45),
                    ),
                    padding: const EdgeInsets.symmetric(vertical: 8),
                  ),
                  onPressed: () async {
                    final scheduled = await BackgroundSolarMonitor
                        .scheduleBackgroundTestIn5Seconds();
                    if (!mounted) return;
                    setState(() {
                      _testNotice = scheduled
                          ? '⏳ Cierra o bloquea el celular ahora: la alerta llegará en ~5s.'
                          : 'Prueba disponible en dispositivo Android.';
                    });
                  },
                  icon: const Icon(Icons.notifications_active_rounded, size: 15),
                  label: const Text(
                    'Probar en 5s',
                    style: TextStyle(fontSize: 11),
                  ),
                ),
              ),
            ],
          ),
          if (_testNotice != null) ...[
            const SizedBox(height: 6),
            Text(
              _testNotice!,
              style: const TextStyle(
                color: Color(0xFF40C4FF),
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const Divider(color: Colors.white12, height: 18),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Versión instalada: $_installedVersion',
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFF00E676),
                  padding:
                      const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  visualDensity: VisualDensity.compact,
                ),
                onPressed: () =>
                    AppUpdateService.checkAndInstallUpdate(context, manual: true),
                icon: const Icon(Icons.system_update_rounded, size: 15),
                label: const Text(
                  'Buscar actualización',
                  style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
