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
  int _reportExportPeriodIndex = 0; // 0: Día, 1: Semana, 2: Mes
  bool _isGeneratingPdf = false;

  static const List<String> _periods = ['Día', 'Semana', 'Mes'];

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

  String _buildReportText(int periodIndex) {
    final stats = widget.viewModel.energyStats;
    final reading = widget.currentReading;
    final autonomy = widget.viewModel.autonomyText;
    final tariff = widget.viewModel.kwhTariffCop;
    final String periodName = _periods[periodIndex];
    final periodStat = _periodStatsFor(periodIndex, stats);
    final double savingsCop = periodStat.loadEnergyKwh * tariff;
    final double surplusKwh = periodStat.effectiveSurplusKwh;
    final double surplusCop = surplusKwh * tariff;

    final now = DateTime.now();
    final nowStr =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')} '
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}';

    final startLine = (periodIndex == 0 && periodStat.solarStartTime.isNotEmpty)
        ? '⏱️ Inicio consumo solar hoy: ${periodStat.solarStartTime}\n'
        : '';

    final batteryLine = reading != null
        ? '🔋 Batería actual: ${reading.batterySoc.toStringAsFixed(1)}% (${reading.batteryVoltage.toStringAsFixed(1)}V)\n'
        : '';

    return '''☀️ INFORME DE RENDIMIENTO SOLAR
Periodo: $periodName • $nowStr
--------------------------------------
${startLine}🏠 Consumo casa atendido: ${periodStat.loadEnergyKwh.toStringAsFixed(2)} kWh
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
    final String periodName = _periods[periodIndex];
    final vm = widget.viewModel;
    final reading = widget.currentReading;
    final stats = vm.energyStats;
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
            pdfFileName:
                'Informe_Solar_${periodName.toLowerCase().replaceAll('í', 'i')}.pdf',
            build: (_) => SolarPdfReportService.buildPdfBytes(
              periodName: periodName,
              stats: stats,
              currentReading: reading,
              autonomyText: autonomy,
              criticalThreshold: threshold,
              timeline: timeline,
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
      final String periodName = _periods[periodIndex];
      final vm = widget.viewModel;
      final file = await SolarPdfReportService.generateAndSavePdf(
        periodName: periodName,
        stats: vm.energyStats,
        currentReading: widget.currentReading,
        autonomyText: vm.autonomyText,
        criticalThreshold: vm.criticalSocThreshold,
        timeline: List<SolarReading>.from(vm.unifiedTimeline),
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
    final reportPreviewStat = _periodStatsFor(_reportExportPeriodIndex, stats);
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
              Row(
                children: [
                  const Text(
                    'Rango:',
                    style: TextStyle(color: Colors.white70, fontSize: 12),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: SegmentedButton<int>(
                      style: SegmentedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        backgroundColor: Colors.black26,
                        selectedBackgroundColor: const Color(0xFF40C4FF),
                        selectedForegroundColor: Colors.black,
                        foregroundColor: Colors.white70,
                      ),
                      segments: const [
                        ButtonSegment(value: 0, label: Text('Día')),
                        ButtonSegment(value: 1, label: Text('Semana')),
                        ButtonSegment(value: 2, label: Text('Mes')),
                      ],
                      selected: {_reportExportPeriodIndex},
                      onSelectionChanged: (val) {
                        setState(() => _reportExportPeriodIndex = val.first);
                      },
                    ),
                  ),
                ],
              ),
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
