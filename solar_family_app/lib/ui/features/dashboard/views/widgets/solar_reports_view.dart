import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';

import 'package:solar_family_monitor/data/services/solar_pdf_report_service.dart';
import 'package:solar_family_monitor/domain/models/solar_energy_stats.dart';
import 'package:solar_family_monitor/domain/models/solar_reading.dart';
import 'package:solar_family_monitor/ui/features/dashboard/view_models/solar_dashboard_view_model.dart';

class SolarReportsView extends StatefulWidget {
  const SolarReportsView({
    super.key,
    required this.viewModel,
    required this.currentReading,
  });

  final SolarDashboardViewModel viewModel;
  final SolarReading? currentReading;

  @override
  State<SolarReportsView> createState() => _SolarReportsViewState();
}

class _SolarReportsViewState extends State<SolarReportsView> {
  int _selectedPeriodIndex = 0; // 0: Día, 1: Semana, 2: Mes
  int _reportExportPeriodIndex = 0; // 0: Día, 1: Semana, 2: Mes, 3: Últimos 30 días, 4: Personalizado
  DateTimeRange? _customDateRange;
  bool _isGeneratingPdf = false;

  static const List<String> _periods = ['Día', 'Semana', 'Mes'];
  static const List<String> _reportPeriods = [
    'Día',
    'Semana',
    'Mes',
    'Últimos 30 días',
    'Personalizado',
  ];

  String _formatShortDate(DateTime dt) =>
      '${dt.day.toString().padLeft(2, '0')}/${dt.month.toString().padLeft(2, '0')}/${dt.year}';

  String _formatCop(double value) {
    final int rounded = value.round();
    final String s = rounded.abs().toString();
    final buffer = StringBuffer();
    int count = 0;
    for (int i = s.length - 1; i >= 0; i--) {
      buffer.write(s[i]);
      count++;
      if (count % 3 == 0 && i > 0) {
        buffer.write('.');
      }
    }
    final prefix = rounded < 0 ? '-\$' : '\$';
    return '$prefix${buffer.toString().split('').reversed.join('')} COP';
  }

  SolarEnergyPeriodStats _periodStatsFor(int index, SolarEnergyStatsBundle stats) {
    return switch (index) {
      0 => stats.day,
      1 => stats.week,
      2 => stats.month,
      _ => stats.day,
    };
  }

  ({
    String label,
    String fileSlug,
    SolarEnergyPeriodStats stats,
    List<SolarDailyStat>? customDays,
    bool isCustomOr30d,
  }) _resolveReportSelection(SolarEnergyStatsBundle bundle) {
    if (_reportExportPeriodIndex == 3) {
      final res = bundle.last30Days();
      return (
        label: 'Últimos 30 días',
        fileSlug: 'ultimos_30_dias',
        stats: res.stats,
        customDays: res.days,
        isCustomOr30d: true,
      );
    }
    if (_reportExportPeriodIndex == 4 && _customDateRange != null) {
      final range = _customDateRange!;
      final rangeLabel =
          '${_formatShortDate(range.start)} - ${_formatShortDate(range.end)}';
      final res = bundle.statsForDateRange(
        start: range.start,
        end: range.end,
        label: rangeLabel,
      );
      return (
        label: rangeLabel,
        fileSlug:
            '${SolarEnergyStatsBundle.formatDateKey(range.start)}_${SolarEnergyStatsBundle.formatDateKey(range.end)}',
        stats: res.stats,
        customDays: res.days,
        isCustomOr30d: true,
      );
    }
    final idx = _reportExportPeriodIndex.clamp(0, 2);
    final name = _periods[idx];
    return (
      label: name,
      fileSlug: name.toLowerCase().replaceAll('í', 'i'),
      stats: _periodStatsFor(idx, bundle),
      customDays: null,
      isCustomOr30d: false,
    );
  }

  Future<void> _pickCustomDateRange(
    BuildContext context,
    SolarEnergyStatsBundle stats,
  ) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    DateTime earliest = today.subtract(const Duration(days: 365));
    if (stats.dailyBreakdown.isNotEmpty) {
      final parsed = DateTime.tryParse(stats.dailyBreakdown.first.dateStr);
      if (parsed != null && parsed.isBefore(earliest)) {
        earliest = parsed;
      }
    }
    final defaultStart = today.subtract(const Duration(days: 6));
    final initialRange = _customDateRange ??
        DateTimeRange(
          start: defaultStart.isBefore(earliest) ? earliest : defaultStart,
          end: today,
        );

    final picked = await showDateRangePicker(
      context: context,
      firstDate: earliest,
      lastDate: today,
      initialDateRange: initialRange,
      helpText: 'Rango personalizado del informe',
      cancelText: 'Cancelar',
      confirmText: 'Aplicar',
      saveText: 'Aplicar',
      builder: (ctx, child) => Theme(
        data: ThemeData.dark().copyWith(
          colorScheme: const ColorScheme.dark(
            primary: Color(0xFF40C4FF),
            onPrimary: Colors.black,
            surface: Color(0xFF161F30),
            onSurface: Colors.white,
          ),
        ),
        child: child!,
      ),
    );

    if (picked != null && mounted) {
      setState(() {
        _customDateRange = picked;
        _reportExportPeriodIndex = 4;
      });
    }
  }

  String _buildReportText(int periodIndex) {
    final stats = widget.viewModel.energyStats;
    final reading = widget.currentReading;
    final autonomy = widget.viewModel.autonomyText;
    final tariff = widget.viewModel.kwhTariffCop;
    final resolved = _resolveReportSelection(stats);
    final String periodName = resolved.label;
    final periodStat = resolved.stats;
    final double savingsCop = periodStat.loadEnergyKwh * tariff;
    final double surplusKwh = periodStat.effectiveSurplusKwh;
    final double surplusCop = surplusKwh * tariff;

    final now = DateTime.now();
    final nowStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    final startLine = (!resolved.isCustomOr30d &&
            periodIndex == 0 &&
            periodStat.solarStartTime.isNotEmpty)
        ? '⏱️ Inicio consumo solar hoy: ${periodStat.solarStartTime}\n'
        : '';

    final daysLine = resolved.customDays != null
        ? '📅 Días con datos: ${resolved.customDays!.length}\n'
        : '';

    final batteryLine = reading != null
        ? '🔋 Batería actual: ${reading.batterySoc.toStringAsFixed(1)}% (${reading.batteryVoltage.toStringAsFixed(1)}V)\n'
        : '';

    return '''☀️ INFORME DE RENDIMIENTO SOLAR
Periodo: $periodName • $nowStr
--------------------------------------
$startLine$daysLine🏠 Consumo casa atendido: ${periodStat.loadEnergyKwh.toStringAsFixed(2)} kWh
🌞 Energía solar producida: ${periodStat.pvEnergyKwh.toStringAsFixed(2)} kWh
💰 Ahorro real (consumo): ${_formatCop(savingsCop)}
⚡ Excedente no exportado: ${surplusKwh.toStringAsFixed(2)} kWh (~${_formatCop(surplusCop)})
💵 Tarifa aplicada: \$${tariff.toStringAsFixed(0)} COP/kWh
🌿 Cobertura solar: ${periodStat.solarCoveragePercent.toStringAsFixed(1)}%
${batteryLine}⏳ Autonomía: $autonomy
--------------------------------------
Monitor Solar Familiar''';
  }

  Future<void> _openPdfPreview(BuildContext context, int periodIndex) async {
    final vm = widget.viewModel;
    final reading = widget.currentReading;
    final stats = vm.energyStats;
    final resolved = _resolveReportSelection(stats);
    final String periodName = resolved.label;
    final autonomy = vm.autonomyText;
    final threshold = vm.criticalSocThreshold;
    final timeline = List<SolarReading>.from(vm.unifiedTimeline);

    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          backgroundColor: const Color(0xFF0B101B),
          appBar: AppBar(
            backgroundColor: const Color(0xFF161F30),
            title: Text('Informe PDF • $periodName'),
          ),
          body: PdfPreview(
            canChangeOrientation: false,
            canChangePageFormat: false,
            pdfFileName: 'Informe_Solar_${resolved.fileSlug}.pdf',
            build: (_) => SolarPdfReportService.buildPdfBytes(
              periodName: periodName,
              stats: stats,
              currentReading: reading,
              autonomyText: autonomy,
              criticalThreshold: threshold,
              timeline: timeline,
              customPeriodStat: resolved.isCustomOr30d ? resolved.stats : null,
              customDays: resolved.customDays,
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _sharePdfReport(BuildContext context, int periodIndex) async {
    if (_isGeneratingPdf) return;
    setState(() => _isGeneratingPdf = true);
    try {
      final vm = widget.viewModel;
      final resolved = _resolveReportSelection(vm.energyStats);
      final String periodName = resolved.label;
      final file = await SolarPdfReportService.generateAndSavePdf(
        periodName: periodName,
        stats: vm.energyStats,
        currentReading: widget.currentReading,
        autonomyText: vm.autonomyText,
        criticalThreshold: vm.criticalSocThreshold,
        timeline: List<SolarReading>.from(vm.unifiedTimeline),
        customPeriodStat: resolved.isCustomOr30d ? resolved.stats : null,
        customDays: resolved.customDays,
        fileSlug: resolved.fileSlug,
      );
      await SharePlus.instance.share(
        ShareParams(
          files: [XFile(file.path)],
          text: '☀️ Informe Solar Familiar ($periodName)',
          subject: 'Informe Solar Familiar - $periodName',
        ),
      );
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Error generando PDF: $e')),
        );
      }
    } finally {
      if (mounted) {
        setState(() => _isGeneratingPdf = false);
      }
    }
  }

  Future<void> _copyReport(BuildContext context, int periodIndex) async {
    final String reportText = _buildReportText(periodIndex);
    await Clipboard.setData(ClipboardData(text: reportText));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(
        content: Text('Informe copiado al portapapeles'),
        duration: Duration(seconds: 2),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final stats = widget.viewModel.energyStats;
    final reading = widget.currentReading;
    final autonomy = widget.viewModel.autonomyText;
    final tariff = widget.viewModel.kwhTariffCop;

    final activePeriodStat = _periodStatsFor(_selectedPeriodIndex, stats);
    final double activeSavingsCop = activePeriodStat.loadEnergyKwh * tariff;
    final double activeSurplusKwh = activePeriodStat.effectiveSurplusKwh;
    final double activeSurplusCop = activeSurplusKwh * tariff;
    final double liveSurplusW = reading != null
        ? (reading.pvPowerW - reading.loadPowerW).clamp(0.0, 99999.0)
        : 0.0;
    final resolvedReport = _resolveReportSelection(stats);
    final reportPreviewStat = resolvedReport.stats;
    final double reportPreviewSavingsCop =
        reportPreviewStat.loadEnergyKwh * tariff;
    final double reportPreviewSurplusKwh =
        reportPreviewStat.effectiveSurplusKwh;
    final double reportPreviewSurplusCop = reportPreviewSurplusKwh * tariff;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // 1. Tarjeta de Autonomía de Batería
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161F30),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: const Color(0xFFB388FF).withValues(alpha: 0.4),
            ),
          ),
          child: Row(
            children: [
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: const Color(0xFFB388FF).withValues(alpha: 0.18),
                  shape: BoxShape.circle,
                ),
                child: const Icon(
                  Icons.timelapse_rounded,
                  color: Color(0xFFB388FF),
                  size: 24,
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'AUTONOMÍA ESTIMADA',
                      style: TextStyle(
                        color: Colors.white60,
                        fontSize: 11,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.5,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      autonomy,
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    if (reading != null) ...[
                      const SizedBox(height: 2),
                      Text(
                        'Batería: ${reading.batterySoc.toStringAsFixed(1)}% • ${reading.batteryVoltage.toStringAsFixed(1)}V',
                        style: const TextStyle(
                          color: Colors.white54,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 2. Tarjeta de Ahorro Económico en Pesos (calculado en vivo sobre consumo de la casa)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161F30),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: const Color(0xFF00E676).withValues(alpha: 0.35),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.savings_outlined,
                        color: Color(0xFF00E676),
                        size: 20,
                      ),
                      SizedBox(width: 8),
                      Text(
                        'AHORRO ENERGÉTICO',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                  Text(
                    '\$${tariff.toStringAsFixed(0)} / kWh',
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              // Selector de Periodo (Día / Semana / Mes)
              _buildPeriodSelector(const Color(0xFF00E676)),

              const SizedBox(height: 14),

              const Text(
                '1. Ahorro real (consumo solar y batería)',
                style: TextStyle(
                  color: Colors.white60,
                  fontSize: 11,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 2),

              // Valor del Ahorro en COP en tiempo real
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Text(
                      _formatCop(activeSavingsCop),
                      style: const TextStyle(
                        color: Color(0xFF00E676),
                        fontSize: 26,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                  if (reading != null && reading.loadPowerW > 5)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFF00E676).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        '+${reading.loadPowerW.toStringAsFixed(0)}W en vivo',
                        style: const TextStyle(
                          color: Color(0xFF00E676),
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(
                    'Consumo: ${activePeriodStat.loadEnergyKwh.toStringAsFixed(2)} kWh',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    'Solar: ${activePeriodStat.pvEnergyKwh.toStringAsFixed(2)} kWh',
                    style: const TextStyle(
                      color: Color(0xFFFFB300),
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (_selectedPeriodIndex == 0 &&
                      activePeriodStat.solarStartTime.isNotEmpty)
                    Text(
                      'Desde ${activePeriodStat.solarStartTime}',
                      style: const TextStyle(
                        color: Colors.white54,
                        fontSize: 11,
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 10),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                decoration: BoxDecoration(
                  color: const Color(0xFFFFB300).withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: const Color(0xFFFFB300).withValues(alpha: 0.22),
                  ),
                ),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    const Flexible(
                      child: Text(
                        '2. Potencial no exportado:',
                        style: TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Text(
                      '${activeSurplusKwh.toStringAsFixed(2)} kWh • ${_formatCop(activeSurplusCop)}',
                      style: const TextStyle(
                        color: Color(0xFFFFB300),
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 3. Tarjeta de Excedentes No Exportados (potencial bidireccional 220V)
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161F30),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(
              color: const Color(0xFFFFB300).withValues(alpha: 0.35),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  const Row(
                    children: [
                      Icon(
                        Icons.bolt_rounded,
                        color: Color(0xFFFFB300),
                        size: 20,
                      ),
                      SizedBox(width: 8),
                      Text(
                        'EXCEDENTE NO EXPORTADO',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 12,
                          fontWeight: FontWeight.w800,
                          letterSpacing: 0.5,
                        ),
                      ),
                    ],
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFB300).withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: const Text(
                      'Sin red 220V',
                      style: TextStyle(
                        color: Color(0xFFFFB300),
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              _buildPeriodSelector(const Color(0xFFFFB300)),
              const SizedBox(height: 14),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  Expanded(
                    child: Text(
                      _formatCop(activeSurplusCop),
                      style: const TextStyle(
                        color: Color(0xFFFFB300),
                        fontSize: 25,
                        fontWeight: FontWeight.w900,
                      ),
                    ),
                  ),
                  if (liveSurplusW > 5)
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: const Color(0xFFFFB300).withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Text(
                        '+${liveSurplusW.toStringAsFixed(0)}W sobrando',
                        style: const TextStyle(
                          color: Color(0xFFFFB300),
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  Text(
                    'Excedente: ${activeSurplusKwh.toStringAsFixed(2)} kWh',
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  Text(
                    'Tarifa ref: \$${tariff.toStringAsFixed(0)} / kWh',
                    style: const TextStyle(
                      color: Colors.white54,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              const Text(
                'Valor estimado si se inyectara a red pública con registro bidireccional 220V.',
                style: TextStyle(
                  color: Colors.white54,
                  fontSize: 11,
                ),
              ),
            ],
          ),
        ),

        const SizedBox(height: 14),

        // 4. Generador y Exportador de Informes
        Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: const Color(0xFF161F30),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: Colors.white12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  Icon(
                    Icons.description_outlined,
                    color: Color(0xFF40C4FF),
                    size: 19,
                  ),
                  SizedBox(width: 8),
                  Text(
                    'INFORME',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      letterSpacing: 0.5,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),

              // Rango de tiempo para el informe
              const Text(
                'Rango:',
                style: TextStyle(color: Colors.white70, fontSize: 12),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: List.generate(_reportPeriods.length, (idx) {
                  final bool isSel = _reportExportPeriodIndex == idx;
                  return InkWell(
                    borderRadius: BorderRadius.circular(9),
                    onTap: () {
                      if (idx == 4) {
                        _pickCustomDateRange(context, stats);
                      } else {
                        setState(() => _reportExportPeriodIndex = idx);
                      }
                    },
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: const EdgeInsets.symmetric(
                          horizontal: 11, vertical: 7),
                      decoration: BoxDecoration(
                        color: isSel
                            ? const Color(0xFF40C4FF)
                            : Colors.black26,
                        borderRadius: BorderRadius.circular(9),
                        border: Border.all(
                          color: isSel
                              ? const Color(0xFF40C4FF)
                              : Colors.white12,
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (idx == 4) ...[
                            Icon(
                              Icons.date_range_rounded,
                              size: 14,
                              color: isSel ? Colors.black : Colors.white70,
                            ),
                            const SizedBox(width: 4),
                          ],
                          Text(
                            _reportPeriods[idx],
                            style: TextStyle(
                              color: isSel ? Colors.black : Colors.white70,
                              fontWeight:
                                  isSel ? FontWeight.w800 : FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                }),
              ),
              if (_reportExportPeriodIndex == 4 && _customDateRange != null) ...[
                const SizedBox(height: 8),
                InkWell(
                  borderRadius: BorderRadius.circular(8),
                  onTap: () => _pickCustomDateRange(context, stats),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                        horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                      color: const Color(0xFF40C4FF).withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: const Color(0xFF40C4FF).withValues(alpha: 0.35),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.calendar_today_rounded,
                          size: 13,
                          color: Color(0xFF40C4FF),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '${_formatShortDate(_customDateRange!.start)} – ${_formatShortDate(_customDateRange!.end)}',
                          style: const TextStyle(
                            color: Color(0xFF40C4FF),
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(width: 6),
                        const Text(
                          '• Cambiar',
                          style: TextStyle(
                            color: Colors.white60,
                            fontSize: 10,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 10),

              // Vista previa en vivo del informe generado
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black26,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: Colors.white10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (resolvedReport.isCustomOr30d)
                      _buildPreviewRow(
                        'Periodo / Días con registro',
                        '${resolvedReport.customDays?.length ?? 0} días',
                        Colors.white70,
                      ),
                    _buildPreviewRow(
                      'Consumo atendido',
                      '${reportPreviewStat.loadEnergyKwh.toStringAsFixed(2)} kWh',
                      Colors.white,
                    ),
                    _buildPreviewRow(
                      'Energía solar producida',
                      '${reportPreviewStat.pvEnergyKwh.toStringAsFixed(2)} kWh',
                      const Color(0xFFFFB300),
                    ),
                    _buildPreviewRow(
                      'Ahorro real',
                      _formatCop(reportPreviewSavingsCop),
                      const Color(0xFF00E676),
                    ),
                    _buildPreviewRow(
                      'Excedente sin exportar',
                      '${reportPreviewSurplusKwh.toStringAsFixed(2)} kWh • ${_formatCop(reportPreviewSurplusCop)}',
                      const Color(0xFFFFB300),
                    ),
                    _buildPreviewRow(
                      'Cobertura solar',
                      '${reportPreviewStat.solarCoveragePercent.toStringAsFixed(1)}%',
                      const Color(0xFF40C4FF),
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 12),

              Row(
                children: [
                  Expanded(
                    flex: 2,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF00E676),
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: () =>
                          _openPdfPreview(context, _reportExportPeriodIndex),
                      icon: const Icon(Icons.picture_as_pdf_rounded, size: 18),
                      label: const Text(
                        'Ver PDF',
                        style: TextStyle(
                            fontWeight: FontWeight.w800, fontSize: 13),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 2,
                    child: ElevatedButton.icon(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF40C4FF),
                        foregroundColor: Colors.black,
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      onPressed: _isGeneratingPdf
                          ? null
                          : () => _sharePdfReport(
                              context, _reportExportPeriodIndex),
                      icon: _isGeneratingPdf
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.black,
                              ),
                            )
                          : const Icon(Icons.share_rounded, size: 18),
                      label: const Text(
                        'Enviar PDF',
                        style: TextStyle(
                            fontWeight: FontWeight.w800, fontSize: 13),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  IconButton(
                    tooltip: 'Copiar resumen',
                    style: IconButton.styleFrom(
                      foregroundColor: Colors.white70,
                      side: const BorderSide(color: Colors.white24),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(10),
                      ),
                    ),
                    onPressed: () =>
                        _copyReport(context, _reportExportPeriodIndex),
                    icon: const Icon(Icons.copy_rounded, size: 18),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildPeriodSelector(Color activeColor) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.black26,
        borderRadius: BorderRadius.circular(10),
      ),
      padding: const EdgeInsets.all(3),
      child: Row(
        children: List.generate(_periods.length, (idx) {
          final isSel = _selectedPeriodIndex == idx;
          return Expanded(
            child: GestureDetector(
              onTap: () => setState(() => _selectedPeriodIndex = idx),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 160),
                padding: const EdgeInsets.symmetric(vertical: 6),
                decoration: BoxDecoration(
                  color: isSel ? activeColor : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Text(
                  _periods[idx],
                  style: TextStyle(
                    color: isSel ? Colors.black : Colors.white70,
                    fontWeight: isSel ? FontWeight.w800 : FontWeight.w600,
                    fontSize: 12,
                  ),
                ),
              ),
            ),
          );
        }),
      ),
    );
  }

  Widget _buildPreviewRow(String label, String value, Color valueColor) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            label,
            style: const TextStyle(color: Colors.white60, fontSize: 11),
          ),
          Text(
            value,
            style: TextStyle(
              color: valueColor,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ],
      ),
    );
  }
}
