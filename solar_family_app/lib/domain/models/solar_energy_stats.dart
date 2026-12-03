import 'dart:math' as math;

/// Estadísticas de generación y ahorro de energía acumuladas (Día, Semana, Mes).
class SolarEnergyPeriodStats {
  const SolarEnergyPeriodStats({
    required this.periodLabel,
    required this.pvEnergyKwh,
    required this.loadEnergyKwh,
    required this.savingsCop,
    required this.solarCoveragePercent,
    this.surplusEnergyKwh,
    this.surplusValueCop,
    this.solarStartTime = '',
  });

  final String periodLabel;
  final double pvEnergyKwh;
  final double loadEnergyKwh;
  final double savingsCop;
  final double solarCoveragePercent;
  final double? surplusEnergyKwh;
  final double? surplusValueCop;
  final String solarStartTime;

  /// Energía solar generada por encima del consumo atendido (no exportada a red).
  double get effectiveSurplusKwh =>
      surplusEnergyKwh ?? math.max(0.0, pvEnergyKwh - loadEnergyKwh);

  /// Valor potencial en COP que habría representado exportar ese excedente.
  double surplusValueWithTariff(double tariffCop) =>
      effectiveSurplusKwh * tariffCop;

  factory SolarEnergyPeriodStats.empty(String label) => SolarEnergyPeriodStats(
        periodLabel: label,
        pvEnergyKwh: 0.0,
        loadEnergyKwh: 0.0,
        savingsCop: 0.0,
        solarCoveragePercent: 100.0,
        surplusEnergyKwh: 0.0,
        surplusValueCop: 0.0,
        solarStartTime: '',
      );

  factory SolarEnergyPeriodStats.fromJson(Map<String, dynamic> json, String label) {
    final pv = (json['pv_energy_kwh'] as num?)?.toDouble() ?? 0.0;
    final load = (json['load_energy_kwh'] as num?)?.toDouble() ?? 0.0;
    final surplus = (json['surplus_energy_kwh'] as num?)?.toDouble() ??
        math.max(0.0, pv - load);
    return SolarEnergyPeriodStats(
      periodLabel: label,
      pvEnergyKwh: pv,
      loadEnergyKwh: load,
      savingsCop: (json['savings_cop'] as num?)?.toDouble() ?? 0.0,
      solarCoveragePercent:
          (json['solar_coverage_percent'] as num?)?.toDouble() ?? 100.0,
      surplusEnergyKwh: surplus,
      surplusValueCop: (json['surplus_value_cop'] as num?)?.toDouble(),
      solarStartTime: (json['solar_start_time'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'pv_energy_kwh': pvEnergyKwh,
        'load_energy_kwh': loadEnergyKwh,
        'savings_cop': savingsCop,
        'surplus_energy_kwh': effectiveSurplusKwh,
        if (surplusValueCop != null) 'surplus_value_cop': surplusValueCop,
        'solar_coverage_percent': solarCoveragePercent,
        'solar_start_time': solarStartTime,
      };

  /// Recalcula el ahorro en pesos (COP) estrictamente en base a la energía
  /// acumulada consumida por la casa (`loadEnergyKwh`) * tarifa $/kWh,
  /// así como el ingreso potencial por excedentes no exportados.
  SolarEnergyPeriodStats withTariff(double tariffCop) {
    final double sav = loadEnergyKwh * tariffCop;
    final double surplus = effectiveSurplusKwh;
    return SolarEnergyPeriodStats(
      periodLabel: periodLabel,
      pvEnergyKwh: pvEnergyKwh,
      loadEnergyKwh: loadEnergyKwh,
      savingsCop: sav,
      solarCoveragePercent: solarCoveragePercent,
      surplusEnergyKwh: surplus,
      surplusValueCop: surplus * tariffCop,
      solarStartTime: solarStartTime,
    );
  }

  SolarEnergyPeriodStats addDelta({
    required double deltaPvKwh,
    required double deltaLoadKwh,
    required double tariffCop,
    String? startTimeOverride,
  }) {
    final newPv = pvEnergyKwh + deltaPvKwh;
    final newLoad = loadEnergyKwh + deltaLoadKwh;
    final newSurplus = math.max(0.0, newPv - newLoad);
    final newCov = newLoad > 0.01
        ? ((newPv / newLoad) * 100.0).clamp(0.0, 100.0)
        : (newPv > 0 ? 100.0 : solarCoveragePercent);
    return SolarEnergyPeriodStats(
      periodLabel: periodLabel,
      pvEnergyKwh: newPv,
      loadEnergyKwh: newLoad,
      savingsCop: newLoad * tariffCop,
      solarCoveragePercent: newCov,
      surplusEnergyKwh: newSurplus,
      surplusValueCop: newSurplus * tariffCop,
      solarStartTime: (solarStartTime.isEmpty && startTimeOverride != null)
          ? startTimeOverride
          : solarStartTime,
    );
  }
}

class SolarDailyStat {
  const SolarDailyStat({
    required this.dateStr,
    required this.pvEnergyKwh,
    required this.loadEnergyKwh,
    required this.minSoc,
    required this.maxSoc,
    required this.solarCoveragePercent,
    required this.savingsCop,
    this.surplusEnergyKwh,
    this.surplusValueCop,
    this.solarStartTime = '',
  });

  final String dateStr;
  final double pvEnergyKwh;
  final double loadEnergyKwh;
  final double minSoc;
  final double maxSoc;
  final double solarCoveragePercent;
  final double savingsCop;
  final double? surplusEnergyKwh;
  final double? surplusValueCop;
  final String solarStartTime;

  double get effectiveSurplusKwh =>
      surplusEnergyKwh ?? math.max(0.0, pvEnergyKwh - loadEnergyKwh);

  double surplusValueWithTariff(double tariffCop) =>
      effectiveSurplusKwh * tariffCop;

  factory SolarDailyStat.fromJson(Map<String, dynamic> json) {
    final pv = (json['pv_energy_kwh'] as num?)?.toDouble() ?? 0.0;
    final load = (json['load_energy_kwh'] as num?)?.toDouble() ?? 0.0;
    final surplus = (json['surplus_energy_kwh'] as num?)?.toDouble() ??
        math.max(0.0, pv - load);
    return SolarDailyStat(
      dateStr: (json['date_str'] as String?) ?? '',
      pvEnergyKwh: pv,
      loadEnergyKwh: load,
      minSoc: (json['min_soc'] as num?)?.toDouble() ?? 0.0,
      maxSoc: (json['max_soc'] as num?)?.toDouble() ?? 100.0,
      solarCoveragePercent:
          (json['solar_coverage_percent'] as num?)?.toDouble() ?? 100.0,
      savingsCop: (json['savings_cop'] as num?)?.toDouble() ?? 0.0,
      surplusEnergyKwh: surplus,
      surplusValueCop: (json['surplus_value_cop'] as num?)?.toDouble(),
      solarStartTime: (json['solar_start_time'] as String?) ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'date_str': dateStr,
        'pv_energy_kwh': pvEnergyKwh,
        'load_energy_kwh': loadEnergyKwh,
        'min_soc': minSoc,
        'max_soc': maxSoc,
        'solar_coverage_percent': solarCoveragePercent,
        'savings_cop': savingsCop,
        'surplus_energy_kwh': effectiveSurplusKwh,
        if (surplusValueCop != null) 'surplus_value_cop': surplusValueCop,
        'solar_start_time': solarStartTime,
      };

  SolarDailyStat withTariff(double tariffCop) {
    final surplus = effectiveSurplusKwh;
    return SolarDailyStat(
      dateStr: dateStr,
      pvEnergyKwh: pvEnergyKwh,
      loadEnergyKwh: loadEnergyKwh,
      minSoc: minSoc,
      maxSoc: maxSoc,
      solarCoveragePercent: solarCoveragePercent,
      savingsCop: loadEnergyKwh * tariffCop,
      surplusEnergyKwh: surplus,
      surplusValueCop: surplus * tariffCop,
      solarStartTime: solarStartTime,
    );
  }
}

class SolarEnergyStatsBundle {
  const SolarEnergyStatsBundle({
    required this.tariffCop,
    required this.day,
    required this.week,
    required this.month,
    required this.updatedAtMs,
    this.isFromBackend = false,
    this.dailyBreakdown = const [],
  });

  final double tariffCop;
  final SolarEnergyPeriodStats day;
  final SolarEnergyPeriodStats week;
  final SolarEnergyPeriodStats month;
  final int updatedAtMs;
  final bool isFromBackend;
  final List<SolarDailyStat> dailyBreakdown;

  factory SolarEnergyStatsBundle.initial({double tariff = 850.0}) {
    return SolarEnergyStatsBundle(
      tariffCop: tariff,
      day: SolarEnergyPeriodStats.empty('Día'),
      week: SolarEnergyPeriodStats.empty('Semana'),
      month: SolarEnergyPeriodStats.empty('Mes'),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      isFromBackend: false,
      dailyBreakdown: const [],
    );
  }

  factory SolarEnergyStatsBundle.fromJson(
    Map<String, dynamic> json, {
    bool isFromBackend = true,
  }) {
    final tariff = (json['tariff_cop'] as num?)?.toDouble() ?? 850.0;
    final rawDaily = json['daily_breakdown'] as List<dynamic>? ?? const [];
    final dailyList = rawDaily
        .whereType<Map<String, dynamic>>()
        .map(SolarDailyStat.fromJson)
        .toList(growable: false);
    return SolarEnergyStatsBundle(
      tariffCop: tariff,
      day: json['day'] is Map<String, dynamic>
          ? SolarEnergyPeriodStats.fromJson(
              json['day'] as Map<String, dynamic>, 'Día')
          : SolarEnergyPeriodStats.empty('Día'),
      week: json['week'] is Map<String, dynamic>
          ? SolarEnergyPeriodStats.fromJson(
              json['week'] as Map<String, dynamic>, 'Semana')
          : SolarEnergyPeriodStats.empty('Semana'),
      month: json['month'] is Map<String, dynamic>
          ? SolarEnergyPeriodStats.fromJson(
              json['month'] as Map<String, dynamic>, 'Mes')
          : SolarEnergyPeriodStats.empty('Mes'),
      updatedAtMs: (json['updated_at_ms'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
      isFromBackend: isFromBackend,
      dailyBreakdown: dailyList,
    );
  }

  Map<String, dynamic> toJson() => {
        'tariff_cop': tariffCop,
        'day': day.toJson(),
        'week': week.toJson(),
        'month': month.toJson(),
        'daily_breakdown': dailyBreakdown.map((e) => e.toJson()).toList(),
        'updated_at_ms': updatedAtMs,
      };

  SolarEnergyStatsBundle withTariff(double newTariffCop) {
    return SolarEnergyStatsBundle(
      tariffCop: newTariffCop,
      day: day.withTariff(newTariffCop),
      week: week.withTariff(newTariffCop),
      month: month.withTariff(newTariffCop),
      updatedAtMs: updatedAtMs,
      isFromBackend: isFromBackend,
      dailyBreakdown: dailyBreakdown
          .map((d) => d.withTariff(newTariffCop))
          .toList(growable: false),
    );
  }

  SolarEnergyStatsBundle addLiveDelta({
    required double deltaPvKwh,
    required double deltaLoadKwh,
    required double tariffCop,
    String? startTimeIfEmpty,
  }) {
    final newDay = day.addDelta(
      deltaPvKwh: deltaPvKwh,
      deltaLoadKwh: deltaLoadKwh,
      tariffCop: tariffCop,
      startTimeOverride: startTimeIfEmpty,
    );
    final now = DateTime.now();
    final todayKey =
        '${now.year}-${now.month.toString().padLeft(2, '0')}-${now.day.toString().padLeft(2, '0')}';
    final updatedDaily = dailyBreakdown.isEmpty
        ? const <SolarDailyStat>[]
        : dailyBreakdown.map((d) {
            if (d.dateStr != todayKey) return d;
            return SolarDailyStat(
              dateStr: d.dateStr,
              pvEnergyKwh: newDay.pvEnergyKwh,
              loadEnergyKwh: newDay.loadEnergyKwh,
              minSoc: d.minSoc,
              maxSoc: d.maxSoc,
              solarCoveragePercent: newDay.solarCoveragePercent,
              savingsCop: newDay.savingsCop,
              surplusEnergyKwh: newDay.effectiveSurplusKwh,
              surplusValueCop: newDay.surplusValueWithTariff(tariffCop),
              solarStartTime: newDay.solarStartTime,
            );
          }).toList(growable: false);

    return SolarEnergyStatsBundle(
      tariffCop: tariffCop,
      day: newDay,
      week: week.addDelta(
        deltaPvKwh: deltaPvKwh,
        deltaLoadKwh: deltaLoadKwh,
        tariffCop: tariffCop,
      ),
      month: month.addDelta(
        deltaPvKwh: deltaPvKwh,
        deltaLoadKwh: deltaLoadKwh,
        tariffCop: tariffCop,
      ),
      updatedAtMs: DateTime.now().millisecondsSinceEpoch,
      isFromBackend: isFromBackend,
      dailyBreakdown: updatedDaily,
    );
  }

  static String formatDateKey(DateTime dt) =>
      '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';

  /// Agrega estadísticas reales y lista de días filtrados para un rango de fechas
  /// personalizado o móvil (ej. Últimos 30 días).
  ({SolarEnergyPeriodStats stats, List<SolarDailyStat> days}) statsForDateRange({
    required DateTime start,
    required DateTime end,
    required String label,
    DateTime? referenceNow,
  }) {
    final DateTime s = start.isAfter(end) ? end : start;
    final DateTime e = start.isAfter(end) ? start : end;
    final String startKey = formatDateKey(s);
    final String endKey = formatDateKey(e);
    final DateTime now = referenceNow ?? DateTime.now();
    final String todayKey = formatDateKey(now);

    final List<SolarDailyStat> days = dailyBreakdown
        .where(
          (d) =>
              d.dateStr.compareTo(startKey) >= 0 &&
              d.dateStr.compareTo(endKey) <= 0,
        )
        .toList();

    final bool includesToday =
        todayKey.compareTo(startKey) >= 0 && todayKey.compareTo(endKey) <= 0;
    if (includesToday &&
        days.every((d) => d.dateStr != todayKey) &&
        (day.pvEnergyKwh > 0 || day.loadEnergyKwh > 0)) {
      days.add(
        SolarDailyStat(
          dateStr: todayKey,
          pvEnergyKwh: day.pvEnergyKwh,
          loadEnergyKwh: day.loadEnergyKwh,
          minSoc: 0.0,
          maxSoc: 100.0,
          solarCoveragePercent: day.solarCoveragePercent,
          savingsCop: day.loadEnergyKwh * tariffCop,
          surplusEnergyKwh: day.effectiveSurplusKwh,
          surplusValueCop: day.effectiveSurplusKwh * tariffCop,
          solarStartTime: day.solarStartTime,
        ),
      );
    }

    days.sort((a, b) => a.dateStr.compareTo(b.dateStr));

    double totalPv = 0.0;
    double totalLoad = 0.0;
    for (final d in days) {
      totalPv += d.pvEnergyKwh;
      totalLoad += d.loadEnergyKwh;
    }
    final double surplus = math.max(0.0, totalPv - totalLoad);
    final double coverage = totalLoad > 0.01
        ? ((totalPv / totalLoad) * 100.0).clamp(0.0, 100.0)
        : (totalPv > 0 ? 100.0 : 100.0);

    return (
      stats: SolarEnergyPeriodStats(
        periodLabel: label,
        pvEnergyKwh: totalPv,
        loadEnergyKwh: totalLoad,
        savingsCop: totalLoad * tariffCop,
        solarCoveragePercent: coverage,
        surplusEnergyKwh: surplus,
        surplusValueCop: surplus * tariffCop,
      ),
      days: List.unmodifiable(days),
    );
  }

  ({SolarEnergyPeriodStats stats, List<SolarDailyStat> days}) last30Days({
    DateTime? referenceNow,
  }) {
    final DateTime now = referenceNow ?? DateTime.now();
    return statsForDateRange(
      start: now.subtract(const Duration(days: 29)),
      end: now,
      label: 'Últimos 30 días',
      referenceNow: now,
    );
  }
}
