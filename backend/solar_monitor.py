#!/usr/bin/env python3
"""
Servicio Local de Monitoreo Solar (MacBook Backend)
===================================================
Lee datos en tiempo real (cada 1-2 segundos) desde el inversor solar
(vía Modbus RTU Serial, Puente Wi-Fi ESP32 o Simulador), almacena el
historial de 24 horas en SQLite local, publica telemetría en formato JSON
a través de Mosquitto MQTT y dispara alertas críticas (Telegram + Llamada
telefónica vía CallMeBot + Alerta MQTT) cuando la batería baja del 30%.
"""

import json
import logging
import math
import os
import random
import signal
import socket
import sqlite3
import ssl
import sys
import threading
import time
from dataclasses import asdict, dataclass
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any, Dict, List, Optional

# Auto-activar el entorno virtual local (venv) si el usuario ejecuta `python3 solar_monitor.py`
# desde una terminal cuyo `python3` global no tiene instalado paho-mqtt.
_BASE_DIR_EARLY = Path(__file__).resolve().parent
_VENV_PYTHON = _BASE_DIR_EARLY / "venv" / "bin" / "python3"
try:
    import paho.mqtt.client as mqtt
    import requests
    from dotenv import load_dotenv
except ModuleNotFoundError:
    if _VENV_PYTHON.exists() and os.environ.get("_SOLAR_VENV_REDIRECTED") != "1":
        os.environ["_SOLAR_VENV_REDIRECTED"] = "1"
        os.execv(str(_VENV_PYTHON), [str(_VENV_PYTHON), *sys.argv])
    raise

# Cargar variables de entorno desde archivo .env si existe
BASE_DIR = Path(__file__).resolve().parent
load_dotenv(BASE_DIR / ".env")

# Configuración de Logging
LOG_DIR = BASE_DIR / "logs"
LOG_DIR.mkdir(exist_ok=True)
logging.basicConfig(
    level=logging.INFO,
    format="%(asctime)s [%(levelname)s] %(message)s",
    handlers=[
        logging.StreamHandler(sys.stdout),
        logging.FileHandler(LOG_DIR / "solar_monitor.log", encoding="utf-8"),
    ],
)
logger = logging.getLogger("SolarMonitor")


@dataclass
class SolarTelemetry:
    """Estructura de datos de telemetría solar en tiempo real."""
    timestamp: str               # ISO-8601 UTC
    epoch_ms: int                # Milisegundos desde epoch para gráficas precisas
    battery_voltage: float       # Voltaje actual del banco de baterías (V)
    battery_soc: float           # Porcentaje estimado de carga SOC (%)
    pv_power_w: float            # Potencia entregada por los paneles solares (W)
    battery_power_w: float       # Potencia neta de batería (+W cargando, -W descargando)
    battery_charge_w: float      # Potencia de carga de la batería (W)
    battery_discharge_w: float   # Potencia de descarga de la batería (W)
    load_power_w: float          # Consumo actual de la casa (W)
    status: str                  # "cargando" | "descargando" | "en_reposo"
    is_critical: bool            # True si battery_soc < CRITICAL_SOC_THRESHOLD
    source_mode: str             # "MODBUS_RTU" | "ESP32_TCP" | "SIMULATOR"
    is_stale: bool = False       # True si la nube/sensor lleva minutos congelado o sin responder
    data_age_seconds: int = 0    # Antigüedad en segundos de la última lectura real


class LocalHistoryDB:
    """Base de datos SQLite ultraligera para conservar las últimas 24 horas de historial."""

    def __init__(self, db_path: Path):
        self.db_path = db_path
        self._init_db()

    def _init_db(self) -> None:
        with sqlite3.connect(self.db_path) as conn:
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS telemetry_history (
                    epoch_ms INTEGER PRIMARY KEY,
                    battery_voltage REAL NOT NULL,
                    battery_soc REAL NOT NULL,
                    pv_power_w REAL NOT NULL,
                    battery_power_w REAL NOT NULL,
                    battery_discharge_w REAL NOT NULL,
                    status TEXT NOT NULL,
                    load_power_w REAL NOT NULL DEFAULT 0.0
                )
                """
            )
            conn.execute(
                "CREATE TABLE IF NOT EXISTS db_meta (key TEXT PRIMARY KEY, val TEXT)"
            )
            conn.execute(
                """
                CREATE TABLE IF NOT EXISTS daily_energy_stats (
                    date_str TEXT PRIMARY KEY,
                    pv_energy_kwh REAL NOT NULL,
                    load_energy_kwh REAL NOT NULL,
                    battery_min_soc REAL NOT NULL DEFAULT 0.0,
                    battery_max_soc REAL NOT NULL DEFAULT 100.0,
                    solar_coverage_percent REAL NOT NULL DEFAULT 100.0,
                    savings_cop REAL NOT NULL DEFAULT 0.0,
                    updated_at INTEGER NOT NULL
                )
                """
            )
            try:
                conn.execute(
                    "ALTER TABLE daily_energy_stats ADD COLUMN solar_start_time TEXT NOT NULL DEFAULT ''"
                )
            except sqlite3.OperationalError:
                pass
            # Corregir registros históricos reales verificados en SmartESS Cloud una sola vez
            if conn.execute("SELECT val FROM db_meta WHERE key = 'daily_stats_verified_v2'").fetchone() is None:
                now_ms = int(time.time() * 1000)
                verified_days = [
                    ("2026-11-08", 0.1, 0.0, 48.0, 100.0, 100.0, 0.0, now_ms, ""),
                    ("2026-11-09", 4.1, 3.9, 45.0, 100.0, 100.0, 3315.0, now_ms, ""),
                    ("2026-11-10", 8.9, 6.7, 40.0, 100.0, 100.0, 5695.0, now_ms, ""),
                    ("2026-11-11", 5.3, 6.1, 33.5, 100.0, 86.9, 5185.0, now_ms, ""),
                ]
                conn.executemany(
                    """
                    INSERT OR REPLACE INTO daily_energy_stats
                    (date_str, pv_energy_kwh, load_energy_kwh, battery_min_soc, battery_max_soc, solar_coverage_percent, savings_cop, updated_at, solar_start_time)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    verified_days,
                )
                conn.execute(
                    "INSERT OR REPLACE INTO db_meta (key, val) VALUES ('daily_stats_verified_v2', '1')"
                )
            try:
                conn.execute(
                    "ALTER TABLE telemetry_history ADD COLUMN load_power_w REAL NOT NULL DEFAULT 0.0"
                )
            except sqlite3.OperationalError:
                pass
            conn.execute(
                "CREATE INDEX IF NOT EXISTS idx_epoch_ms ON telemetry_history(epoch_ms)"
            )
            # Limpiar una única vez registros antiguos descalibrados (ej. 85% / 97% / 70% fijo en noche)
            meta_cur = conn.execute(
                "SELECT val FROM db_meta WHERE key = 'soc_calibration_v6'"
            )
            if meta_cur.fetchone() is None:
                conn.execute("DELETE FROM telemetry_history")
                conn.execute(
                    "INSERT OR REPLACE INTO db_meta (key, val) VALUES ('soc_calibration_v6', '1')"
                )
            conn.commit()
            cursor = conn.execute("SELECT COUNT(*) FROM telemetry_history")
            count = cursor.fetchone()[0]
            mode = os.getenv("CONNECTION_MODE", "SIMULATOR").upper()
            if count == 0 and mode != "SMARTESS_CLOUD":
                logger.info("Inicializando base de datos con curva histórica base de 24h...")
                self._seed_24h_history(conn)

    def _seed_24h_history(self, conn: sqlite3.Connection) -> None:
        now_ms = int(time.time() * 1000)
        start_ms = now_ms - (24 * 3600 * 1000)
        step_ms = 5 * 60 * 1000  # 1 punto cada 5 minutos (288 puntos para 24h)
        rows = []
        soc = 68.0
        for ts_ms in range(start_ms, now_ms, step_ms):
            dt = datetime.fromtimestamp(ts_ms / 1000.0)
            hour_float = dt.hour + dt.minute / 60.0
            # Curva solar diurna entre 6:30 y 18:30
            if 6.5 <= hour_float <= 18.5:
                sun_factor = math.sin(math.pi * (hour_float - 6.5) / 12.0)
                pv_w = round(max(0.0, 2400.0 * (sun_factor ** 1.4) + random.uniform(-60, 60)), 1)
            else:
                pv_w = 0.0

            load_w = round(380.0 + 220.0 * math.sin((hour_float - 19.0) * math.pi / 12.0) ** 2 + random.uniform(-30, 30), 1)
            net_batt_w = round(pv_w - load_w, 1)
            discharge_w = round(abs(net_batt_w) if net_batt_w < 0 else 0.0, 1)

            # Evolución de SOC
            soc_delta = (net_batt_w * (5.0 / 60.0)) / 5000.0 * 100.0  # Banco de ~5kWh
            soc = max(22.0, min(100.0, soc + soc_delta))
            voltage = round(46.0 + (soc / 100.0) * 8.4 + (0.3 if net_batt_w > 50 else -0.2), 2)

            if net_batt_w > 25.0:
                status = "cargando"
            elif net_batt_w < -25.0:
                status = "descargando"
            else:
                status = "en_reposo"

            rows.append((ts_ms, voltage, round(soc, 1), pv_w, net_batt_w, discharge_w, status))

        conn.executemany(
            """
            INSERT OR IGNORE INTO telemetry_history
            (epoch_ms, battery_voltage, battery_soc, pv_power_w, battery_power_w, battery_discharge_w, status)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """,
            rows,
        )
        conn.commit()

    def insert_sample(self, sample: SolarTelemetry) -> None:
        with sqlite3.connect(self.db_path) as conn:
            # INSERT OR IGNORE garantiza que los registros históricos pasados sean 100% inmutables
            conn.execute(
                """
                INSERT OR IGNORE INTO telemetry_history
                (epoch_ms, battery_voltage, battery_soc, pv_power_w, battery_power_w, battery_discharge_w, status, load_power_w)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    sample.epoch_ms,
                    sample.battery_voltage,
                    sample.battery_soc,
                    sample.pv_power_w,
                    sample.battery_power_w,
                    sample.battery_discharge_w,
                    sample.status,
                    sample.load_power_w,
                ),
            )
            # Limpiar datos de más de 24 horas
            cutoff_ms = sample.epoch_ms - (24 * 3600 * 1000)
            conn.execute("DELETE FROM telemetry_history WHERE epoch_ms < ?", (cutoff_ms,))
            conn.commit()

    def bulk_upsert_cloud_history(self, points: List[Dict]) -> None:
        if not points:
            return
        rows = [
            (
                int(p["epoch_ms"]),
                float(p["battery_voltage"]),
                float(p["battery_soc"]),
                float(p["pv_power_w"]),
                float(p["battery_power_w"]),
                float(p["battery_discharge_w"]),
                str(p["status"]),
                float(p.get("load_power_w", 0.0)),
            )
            for p in points
        ]
        with sqlite3.connect(self.db_path) as conn:
            conn.executemany(
                """
                INSERT OR REPLACE INTO telemetry_history
                (epoch_ms, battery_voltage, battery_soc, pv_power_w, battery_power_w, battery_discharge_w, status, load_power_w)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """,
                rows,
            )
            conn.commit()

    def get_meta(self, key: str, default: str = "") -> str:
        with sqlite3.connect(self.db_path) as conn:
            row = conn.execute("SELECT val FROM db_meta WHERE key = ?", (key,)).fetchone()
            return row[0] if row and row[0] is not None else default

    def set_meta(self, key: str, val: str) -> None:
        with sqlite3.connect(self.db_path) as conn:
            conn.execute("INSERT OR REPLACE INTO db_meta (key, val) VALUES (?, ?)", (key, str(val)))
            conn.commit()

    def get_latest_sample(self) -> Optional[Dict[str, Any]]:
        with sqlite3.connect(self.db_path) as conn:
            row = conn.execute(
                """
                SELECT epoch_ms, battery_voltage, battery_soc, pv_power_w,
                       battery_power_w, battery_discharge_w, status, load_power_w
                FROM telemetry_history
                ORDER BY epoch_ms DESC
                LIMIT 1
                """
            ).fetchone()
            if not row:
                return None
            return {
                "epoch_ms": int(row[0]),
                "battery_voltage": float(row[1]),
                "battery_soc": float(row[2]),
                "pv_power_w": float(row[3]),
                "battery_power_w": float(row[4]),
                "battery_discharge_w": float(row[5]),
                "status": str(row[6]),
                "load_power_w": float(row[7]),
            }

    def upsert_cloud_daily_totals(
        self,
        daily_totals: Dict[str, Dict[str, Any]],
        tariff_cop: float = 850.0,
    ) -> None:
        """Sincroniza los totales diarios reales reportados por SmartESS sin degradar ni truncar días completos."""
        if not daily_totals:
            return
        now_ms = int(time.time() * 1000)
        today_str = datetime.now().strftime("%Y-%m-%d")
        with sqlite3.connect(self.db_path) as conn:
            for date_str, info in daily_totals.items():
                if date_str == today_str:
                    # El día de hoy se recalcula siempre en vivo combinando nube + integración 1s
                    continue
                pv_kwh = round(float(info.get("pv_energy_kwh", 0.0)), 3)
                load_kwh = round(float(info.get("load_energy_kwh", 0.0)), 3)
                min_soc = round(float(info.get("min_soc", 0.0)), 1)
                max_soc = round(float(info.get("max_soc", 100.0)), 1)
                start_t = str(info.get("solar_start_time", ""))

                existing = conn.execute(
                    "SELECT pv_energy_kwh, load_energy_kwh, battery_min_soc, battery_max_soc, solar_start_time "
                    "FROM daily_energy_stats WHERE date_str = ?",
                    (date_str,),
                ).fetchone()
                if existing:
                    ex_pv, ex_load, ex_min_s, ex_max_s, ex_start = existing
                    # Nunca sobrescribir un registro diario con un total truncado menor
                    pv_kwh = max(float(ex_pv or 0.0), pv_kwh)
                    load_kwh = max(float(ex_load or 0.0), load_kwh)
                    if ex_min_s and (min_soc <= 0.0 or ex_min_s < min_soc):
                        min_soc = float(ex_min_s)
                    if ex_max_s and ex_max_s > max_soc:
                        max_soc = float(ex_max_s)
                    if ex_start and (not start_t or ex_start < start_t):
                        start_t = str(ex_start)

                cov = round(min(100.0, (pv_kwh / max(0.01, load_kwh)) * 100.0), 1) if load_kwh > 0 else 100.0
                sav = round(load_kwh * tariff_cop, 0)
                conn.execute(
                    """
                    INSERT OR REPLACE INTO daily_energy_stats
                    (date_str, pv_energy_kwh, load_energy_kwh, battery_min_soc, battery_max_soc, solar_coverage_percent, savings_cop, updated_at, solar_start_time)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    (date_str, pv_kwh, load_kwh, min_soc, max_soc, cov, sav, now_ms, start_t),
                )
            conn.commit()

    def recompute_today_energy(
        self,
        tariff_cop: float = 850.0,
        live_extra_pv_kwh: float = 0.0,
        live_extra_load_kwh: float = 0.0,
        cloud_pv_today: float = 0.0,
        cloud_load_today: float = 0.0,
        cloud_start_time: str = "",
    ) -> Dict[str, Any]:
        """
        Integra la energía real consumida por la casa (PLoad) y generada por PV desde las 00:00 locales
        de hoy hasta el instante actual, calculando el ahorro diario en pesos (COP) en base a la
        energía acumulada consumida por la casa usando energía solar.
        """
        now = datetime.now()
        today_str = now.strftime("%Y-%m-%d")
        midnight_dt = now.replace(hour=0, minute=0, second=0, microsecond=0)
        midnight_ms = int(midnight_dt.timestamp() * 1000)

        with sqlite3.connect(self.db_path) as conn:
            rows = conn.execute(
                """
                SELECT epoch_ms, pv_power_w, load_power_w, battery_soc
                FROM telemetry_history
                WHERE epoch_ms >= ?
                ORDER BY epoch_ms ASC
                """,
                (midnight_ms,),
            ).fetchall()

        integrated_pv_kwh = 0.0
        integrated_load_kwh = 0.0
        min_soc = 100.0
        max_soc = 0.0
        first_load_time = ""

        if rows:
            for idx, (ep, pv_w, load_w, soc) in enumerate(rows):
                if soc > 0:
                    min_soc = min(min_soc, soc)
                    max_soc = max(max_soc, soc)
                if load_w > 5.0 and not first_load_time:
                    first_load_time = datetime.fromtimestamp(ep / 1000.0).strftime("%H:%M")
                if idx > 0:
                    prev_ep, prev_pv, prev_load, _ = rows[idx - 1]
                    dt_s = max(0.0, min(600.0, (ep - prev_ep) / 1000.0))
                    dt_h = dt_s / 3600.0
                    integrated_pv_kwh += ((prev_pv + pv_w) / 2.0) * dt_h / 1000.0
                    integrated_load_kwh += ((prev_load + load_w) / 2.0) * dt_h / 1000.0
        else:
            min_soc = 0.0
            max_soc = 100.0

        total_pv_kwh = round(max(integrated_pv_kwh + live_extra_pv_kwh, cloud_pv_today), 3)
        total_load_kwh = round(max(integrated_load_kwh + live_extra_load_kwh, cloud_load_today), 3)

        if not first_load_time:
            first_load_time = cloud_start_time
        elif cloud_start_time and cloud_start_time < first_load_time:
            first_load_time = cloud_start_time

        # El ahorro económico diario se calcula sobre la energía acumulada consumida por la casa en solar
        savings_cop = round(total_load_kwh * tariff_cop, 0)
        surplus_kwh = round(max(0.0, total_pv_kwh - total_load_kwh), 3)
        surplus_value_cop = round(surplus_kwh * tariff_cop, 0)
        cov_pct = round(min(100.0, (total_pv_kwh / max(0.01, total_load_kwh)) * 100.0), 1) if total_load_kwh > 0 else (100.0 if total_pv_kwh > 0 else 0.0)
        now_ms = int(time.time() * 1000)

        with sqlite3.connect(self.db_path) as conn:
            conn.execute(
                """
                INSERT OR REPLACE INTO daily_energy_stats
                (date_str, pv_energy_kwh, load_energy_kwh, battery_min_soc, battery_max_soc, solar_coverage_percent, savings_cop, updated_at, solar_start_time)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    today_str,
                    total_pv_kwh,
                    total_load_kwh,
                    round(min_soc, 1) if rows else 0.0,
                    round(max_soc, 1) if rows else 100.0,
                    cov_pct,
                    savings_cop,
                    now_ms,
                    first_load_time,
                ),
            )
            conn.commit()

        return {
            "pv_energy_kwh": total_pv_kwh,
            "load_energy_kwh": total_load_kwh,
            "savings_cop": savings_cop,
            "surplus_energy_kwh": surplus_kwh,
            "surplus_value_cop": surplus_value_cop,
            "solar_coverage_percent": cov_pct,
            "solar_start_time": first_load_time,
        }

    def get_energy_stats(
        self,
        tariff_cop: float = 850.0,
        live_extra_pv_kwh: float = 0.0,
        live_extra_load_kwh: float = 0.0,
        cloud_pv_today: float = 0.0,
        cloud_load_today: float = 0.0,
        cloud_start_time: str = "",
    ) -> Dict[str, Any]:
        """
        Calcula las estadísticas agregadas de energía (kWh) y ahorro en pesos (COP)
        para el Día actual, la Semana actual (últimos 7 días) y el Mes actual,
        con ahorro calculado sobre la energía acumulada consumida por la casa.
        """
        now = datetime.now()
        today_str = now.strftime("%Y-%m-%d")
        week_start_str = (now - timedelta(days=6)).strftime("%Y-%m-%d")
        month_prefix = now.strftime("%Y-%m")

        # 1. Recalcular el día de hoy en tiempo real
        day_stats = self.recompute_today_energy(
            tariff_cop=tariff_cop,
            live_extra_pv_kwh=live_extra_pv_kwh,
            live_extra_load_kwh=live_extra_load_kwh,
            cloud_pv_today=cloud_pv_today,
            cloud_load_today=cloud_load_today,
            cloud_start_time=cloud_start_time,
        )

        with sqlite3.connect(self.db_path) as conn:
            # 2. Últimos 7 días (Semana)
            cur_week = conn.execute(
                "SELECT SUM(pv_energy_kwh), SUM(load_energy_kwh) "
                "FROM daily_energy_stats "
                "WHERE date_str >= ? AND date_str <= ?",
                (week_start_str, today_str),
            ).fetchone()

            # 3. Mes actual
            cur_month = conn.execute(
                "SELECT SUM(pv_energy_kwh), SUM(load_energy_kwh) "
                "FROM daily_energy_stats "
                "WHERE date_str LIKE ?",
                (f"{month_prefix}%",),
            ).fetchone()

            # 4. Desglose diario real de hasta los últimos 180 días para gráficas, rango 30d/personalizado y tablas PDF
            daily_rows = conn.execute(
                """
                SELECT date_str, pv_energy_kwh, load_energy_kwh, battery_min_soc, battery_max_soc, solar_coverage_percent, solar_start_time
                FROM daily_energy_stats
                ORDER BY date_str DESC
                LIMIT 180
                """
            ).fetchall()

        # Semana
        pv_week = round(float(cur_week[0] or 0.0), 3)
        load_week = round(float(cur_week[1] or 0.0), 3)
        cov_week = round(min(100.0, (pv_week / max(0.01, load_week)) * 100.0), 1) if load_week > 0 else 100.0
        sav_week = round(load_week * tariff_cop, 0)
        surplus_week = round(max(0.0, pv_week - load_week), 3)
        surplus_val_week = round(surplus_week * tariff_cop, 0)

        # Mes
        pv_month = round(float(cur_month[0] or 0.0), 3)
        load_month = round(float(cur_month[1] or 0.0), 3)
        cov_month = round(min(100.0, (pv_month / max(0.01, load_month)) * 100.0), 1) if load_month > 0 else 100.0
        sav_month = round(load_month * tariff_cop, 0)
        surplus_month = round(max(0.0, pv_month - load_month), 3)
        surplus_val_month = round(surplus_month * tariff_cop, 0)

        daily_breakdown = [
            {
                "date_str": r[0],
                "pv_energy_kwh": round(float(r[1] or 0.0), 3),
                "load_energy_kwh": round(float(r[2] or 0.0), 3),
                "min_soc": round(float(r[3] or 0.0), 1),
                "max_soc": round(float(r[4] or 100.0), 1),
                "solar_coverage_percent": round(float(r[5] or 100.0), 1),
                "savings_cop": round(float(r[2] or 0.0) * tariff_cop, 0),
                "surplus_energy_kwh": round(max(0.0, float(r[1] or 0.0) - float(r[2] or 0.0)), 3),
                "surplus_value_cop": round(max(0.0, float(r[1] or 0.0) - float(r[2] or 0.0)) * tariff_cop, 0),
                "solar_start_time": str(r[6] or ""),
            }
            for r in reversed(daily_rows)
        ]

        return {
            "tariff_cop": tariff_cop,
            "day": day_stats,
            "week": {
                "pv_energy_kwh": pv_week,
                "load_energy_kwh": load_week,
                "savings_cop": sav_week,
                "surplus_energy_kwh": surplus_week,
                "surplus_value_cop": surplus_val_week,
                "solar_coverage_percent": cov_week,
                "solar_start_time": "",
            },
            "month": {
                "pv_energy_kwh": pv_month,
                "load_energy_kwh": load_month,
                "savings_cop": sav_month,
                "surplus_energy_kwh": surplus_month,
                "surplus_value_cop": surplus_val_month,
                "solar_coverage_percent": cov_month,
                "solar_start_time": "",
            },
            "daily_breakdown": daily_breakdown,
            "updated_at_ms": int(time.time() * 1000),
        }

    def get_last_24h_downsampled(self, max_points: int = 500) -> List[Dict]:
        """
        Devuelve el historial de las últimas 24 horas usando cubetas de tiempo fijas
        (ancladas a epoch_ms) en lugar de salto de índices (`rows[::step]`).
        Así, al insertar nuevas lecturas cada 15s, los puntos históricos del pasado
        NUNCA cambian ni se desplazan en la gráfica.
        """
        now_ms = int(time.time() * 1000)
        cutoff_ms = now_ms - (24 * 3600 * 1000)
        recent_high_res_cutoff = now_ms - (60 * 60 * 1000)  # Última hora a resolución completa
        with sqlite3.connect(self.db_path) as conn:
            cursor = conn.execute(
                """
                SELECT epoch_ms, battery_voltage, battery_soc, pv_power_w, battery_power_w, battery_discharge_w, status, load_power_w
                FROM telemetry_history
                WHERE epoch_ms >= ?
                ORDER BY epoch_ms ASC
                """,
                (cutoff_ms,),
            )
            rows = cursor.fetchall()

        if not rows:
            return []

        # Si hay menos de max_points o estamos dentro del límite, usar cubetas fijas de 3 min (180_000 ms)
        # para datos de más de 1 hora de antigüedad, y resolución completa para la última hora.
        bucket_ms = 180_000
        seen_buckets = set()
        sampled = []
        for r in rows:
            ts = r[0]
            if ts >= recent_high_res_cutoff:
                sampled.append(r)
            else:
                b_id = ts // bucket_ms
                if b_id not in seen_buckets:
                    seen_buckets.add(b_id)
                    sampled.append(r)

        if rows[-1] != sampled[-1]:
            sampled.append(rows[-1])

        return [
            {
                "epoch_ms": r[0],
                "battery_voltage": r[1],
                "battery_soc": r[2],
                "pv_power_w": r[3],
                "battery_power_w": r[4],
                "battery_discharge_w": r[5],
                "status": r[6],
                "load_power_w": r[7] if r[7] > 0 else max(0.0, round(r[3] - r[4], 1)),
            }
            for r in sampled
        ]


class CriticalAlertManager:
    """
    Gestiona el envío de alertas críticas gratuitas (mensajes de alta prioridad
    y llamadas automatizadas por Telegram/CallMeBot + tópico MQTT de alarma)
    cuando el nivel de batería baja del 30%.
    """

    def __init__(self, threshold_soc: float, cooldown_sec: int):
        self.threshold_soc = threshold_soc
        self.cooldown_sec = cooldown_sec
        self.last_alert_time = 0.0
        self.telegram_enabled = os.getenv("TELEGRAM_ENABLED", "false").lower() == "true"
        self.telegram_token = os.getenv("TELEGRAM_BOT_TOKEN", "")
        self.telegram_chat_id = os.getenv("TELEGRAM_CHAT_ID", "")
        self.callmebot_enabled = os.getenv("CALLMEBOT_ENABLED", "false").lower() == "true"
        self.callmebot_user = os.getenv("CALLMEBOT_USER", "")

    def check_and_trigger(
        self,
        telemetry: SolarTelemetry,
        mqtt_client: mqtt.Client,
        alert_topic: str,
        publish_fn=None,
        force: bool = False,
    ) -> None:
        should_alert = (
            telemetry.battery_soc < self.threshold_soc
            and telemetry.load_power_w > 15.0
            and telemetry.battery_power_w <= 20.0
        )
        if not force and not should_alert:
            # Si la carga de la casa se desconectó (red pública), está cargando o ya subió del umbral,
            # reiniciar cooldown para volver a avisar cuando baje de nuevo con carga activa.
            self.last_alert_time = 0.0
            return

        now = time.time()
        if not force and (now - self.last_alert_time) < self.cooldown_sec:
            return

        self.last_alert_time = now
        alert_msg = (
            f"🚨 ALERTA CRÍTICA SOLAR 🚨\n"
            f"Nivel de batería bajo: {telemetry.battery_soc:.1f}% ({telemetry.battery_voltage:.2f}V)\n"
            f"Estado: {telemetry.status.upper()}\n"
            f"Consumo casa: {telemetry.load_power_w:.0f} W\n"
            f"Descarga actual: {telemetry.battery_discharge_w:.0f} W\n"
            f"Generación Solar: {telemetry.pv_power_w:.0f} W"
        )
        logger.warning(
            f"Disparando alerta crítica (< {self.threshold_soc}% con carga={telemetry.load_power_w:.0f}W): {telemetry.battery_soc}%"
        )

        # 1. Publicar evento en el tópico de alerta MQTT para que todos los celulares en casa
        # y remotos disparen la alerta inmediatamente
        alert_payload = {
            "timestamp": telemetry.timestamp,
            "epoch_ms": telemetry.epoch_ms,
            "level": "CRITICAL",
            "title": "⚠️ ¡BATERÍA SOLAR CRÍTICA!",
            "message": alert_msg,
            "battery_soc": telemetry.battery_soc,
            "battery_voltage": telemetry.battery_voltage,
            "battery_discharge_w": telemetry.battery_discharge_w,
            "load_power_w": telemetry.load_power_w,
            "is_test": force,
        }
        payload_str = json.dumps(alert_payload)
        if publish_fn is not None:
            publish_fn(alert_topic, payload_str, qos=1, retain=False)
        else:
            mqtt_client.publish(alert_topic, payload_str, qos=1, retain=False)

        # 2. Enviar mensaje prioritario por Telegram Bot API (si está configurado)
        if self.telegram_enabled and self.telegram_token and self.telegram_chat_id:
            self._send_telegram_message(alert_msg)

        # 3. Realizar llamada telefónica de voz gratuita vía CallMeBot API (si está configurado)
        if self.callmebot_enabled and self.callmebot_user:
            self._trigger_phone_call(telemetry.battery_soc)

    def _send_telegram_message(self, text: str) -> None:
        try:
            url = f"https://api.telegram.org/bot{self.telegram_token}/sendMessage"
            resp = requests.post(
                url,
                json={
                    "chat_id": self.telegram_chat_id,
                    "text": text,
                    "disable_notification": False,
                },
                timeout=5,
            )
            if resp.status_code == 200:
                logger.info("Alerta crítica enviada por Telegram exitosamente.")
            else:
                logger.error(f"Error al enviar Telegram ({resp.status_code}): {resp.text}")
        except Exception as exc:
            logger.error(f"Excepción enviando alerta a Telegram: {exc}")

    def _trigger_phone_call(self, soc: float) -> None:
        try:
            voice_msg = (
                f"Alerta critica del sistema solar de casa. "
                f"La bateria ha descendido al {int(soc)} por ciento. "
                f"Por favor reduzca el consumo electrico."
            )
            url = "http://api.callmebot.com/start.php"
            resp = requests.get(
                url,
                params={
                    "user": self.callmebot_user,
                    "text": voice_msg,
                    "lang": "es-ES-Standard-A",
                    "rpt": 2,
                },
                timeout=8,
            )
            logger.info(f"Llamada de alerta vía CallMeBot disparada (HTTP {resp.status_code}).")
        except Exception as exc:
            logger.error(f"Excepción disparando llamada CallMeBot: {exc}")


class InverterReader:
    """
    Lector universal de inversor solar:
    Soporta lectura real por Modbus RTU (RS485/USB), puente TCP sobre ESP32,
    y modo Simulador físico para validación completa sin hardware.
    """

    def __init__(self, mode: str):
        self.mode = mode.upper()
        self.serial_port = os.getenv("SERIAL_PORT", "/dev/tty.usbserial-1410")
        self.baudrate = int(os.getenv("SERIAL_BAUDRATE", "9600"))
        self.slave_id = int(os.getenv("MODBUS_SLAVE_ID", "1"))
        self.esp32_host = os.getenv("ESP32_HOST", "192.168.1.50")
        self.esp32_port = int(os.getenv("ESP32_PORT", "8888"))
        self.v_min = float(os.getenv("BATTERY_MIN_VOLTAGE", "44.0"))
        self.v_max = float(os.getenv("BATTERY_MAX_VOLTAGE", "56.4"))

        # Estado interno del simulador para transiciones suaves y realistas
        self._sim_soc = 78.5
        self._sim_direction = -1.0  # Descargando o cargando suavemente
        self._smartess_lock = threading.Lock()
        self._smartess_client = None

    def get_smartess_client(self):
        with self._smartess_lock:
            if self._smartess_client is None:
                from smartess_cloud import SmartESSCloudClient
                email = os.getenv("SMARTESS_EMAIL", "Federman9915@gmail.com")
                password = os.getenv("SMARTESS_PASSWORD", "Federman99")
                self._smartess_client = SmartESSCloudClient(email=email, password=password)
            return self._smartess_client

    def read_telemetry(self) -> SolarTelemetry:
        if self.mode == "SMARTESS_CLOUD":
            return self._read_smartess_cloud()
        elif self.mode == "MUST_WIFI_PLUG":
            return self._read_must_wifi_plug()
        elif self.mode == "MODBUS_RTU":
            return self._read_modbus_rtu()
        elif self.mode == "ESP32_TCP":
            return self._read_esp32_bridge()
        else:
            return self._read_simulator()

    def _read_smartess_cloud(self) -> SolarTelemetry:
        """
        Lee los datos reales de tu inversor MUST a través de la API oficial de SmartESS Cloud.
        Funciona desde cualquier piso de la casa sin importar a qué red Wi-Fi esté la Mac.
        """
        client = self.get_smartess_client()
        data = client.get_latest_telemetry()
        if not data:
            logger.warning("SmartESS Cloud sin respuesta; manteniendo última muestra real de BD como congelada.")
            last_db = LocalHistoryDB(BASE_DIR / "solar_history.db").get_latest_sample()
            if last_db:
                now = datetime.now(timezone.utc)
                age_s = max(0, int((now.timestamp() * 1000 - last_db["epoch_ms"]) / 1000))
                batt_w = float(last_db["battery_power_w"])
                return SolarTelemetry(
                    timestamp=now.isoformat(),
                    epoch_ms=int(now.timestamp() * 1000),
                    battery_voltage=round(float(last_db["battery_voltage"]), 2),
                    battery_soc=round(float(last_db["battery_soc"]), 1),
                    pv_power_w=round(float(last_db["pv_power_w"]), 1),
                    battery_power_w=round(batt_w, 1),
                    battery_charge_w=round(max(0.0, batt_w), 1),
                    battery_discharge_w=round(max(0.0, -batt_w), 1),
                    load_power_w=round(float(last_db["load_power_w"]), 1),
                    status=str(last_db["status"]),
                    is_critical=False,
                    source_mode="SMARTESS_CLOUD",
                    is_stale=True,
                    data_age_seconds=age_s,
                )
            now = datetime.now(timezone.utc)
            return SolarTelemetry(
                timestamp=now.isoformat(),
                epoch_ms=int(now.timestamp() * 1000),
                battery_voltage=0.0,
                battery_soc=0.0,
                pv_power_w=0.0,
                battery_power_w=0.0,
                battery_charge_w=0.0,
                battery_discharge_w=0.0,
                load_power_w=0.0,
                status="en_reposo",
                is_critical=False,
                source_mode="SMARTESS_CLOUD",
                is_stale=True,
                data_age_seconds=0,
            )

        # Extraer variables reales
        pv_w = float(data.get("pv_power_w", 0.0))
        load_w = float(data.get("load_power_w", 0.0))
        batt_w = float(data.get("battery_power_w", 0.0))
        soc = float(data.get("battery_soc", 0.0))
        batt_v = float(data.get("battery_voltage", 0.0))
        is_stale = bool(data.get("is_stale", False))
        data_age_seconds = int(data.get("data_age_seconds", 0) or 0)

        # Si el inversor reporta SOC 0% por ser baterías de plomo-ácido o sin BMS CAN,
        # estimar el SOC a partir de la curva de voltaje de 48V o potencias
        if soc <= 0.0:
            if batt_v > 40.0:
                soc = self._estimate_soc_from_voltage(batt_v)
            else:
                soc = 75.0 if batt_w >= 0 else 60.0

        if batt_v <= 0.0:
            batt_v = round(48.0 + (soc / 100.0) * 6.5, 2)

        charge_w = max(0.0, batt_w)
        discharge_w = max(0.0, -batt_w)

        # Determinar estado operativo
        if batt_w > 15.0 or (pv_w > load_w and pv_w > 50.0):
            status = "cargando"
        elif batt_w < -15.0 or load_w > pv_w:
            status = "descargando"
        else:
            status = "en_reposo"

        now = datetime.now(timezone.utc)
        threshold = float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0"))

        return SolarTelemetry(
            timestamp=now.isoformat(),
            epoch_ms=int(now.timestamp() * 1000),
            battery_voltage=round(batt_v, 2),
            battery_soc=round(soc, 1),
            pv_power_w=round(pv_w, 1),
            battery_power_w=round(batt_w, 1),
            battery_charge_w=round(charge_w, 1),
            battery_discharge_w=round(discharge_w, 1),
            load_power_w=round(load_w, 1),
            status=status,
            is_critical=(not is_stale and soc < threshold and load_w > 15.0 and batt_w <= 20.0),
            source_mode="SMARTESS_CLOUD",
            is_stale=is_stale,
            data_age_seconds=data_age_seconds,
        )

    def _read_must_wifi_plug(self) -> SolarTelemetry:
        """
        Lee el Wi-Fi Plug Pro del inversor MUST en la red local cada 1.5s
        utilizando protocolo Solarman V5 / Modbus TCP en el puerto 8899.
        """
        from must_wifi_plug import MustWifiPlugClient

        host = os.getenv("MUST_WIFI_IP", "192.168.1.85")
        port = int(os.getenv("MUST_WIFI_PORT", "8899"))
        serial_str = os.getenv("MUST_WIFI_SERIAL", "33239850769")
        start_reg = int(os.getenv("MUST_MODBUS_START_REG", "15201"))

        # Convertir serial a entero (tomar los últimos 10 dígitos o hash numérico si excede 32 bits)
        serial_int = int(serial_str) & 0xFFFFFFFF

        client = MustWifiPlugClient(host=host, serial_number=serial_int, port=port)
        regs = client.read_holding_registers(start_register=start_reg, count=15)

        if not regs or len(regs) < 11:
            # Si el plug está reiniciándose o fuera de cobertura momentánea, reintentar con simulador transitorio
            logger.warning(f"No hubo respuesta del Wi-Fi Plug en {host}:{port}. Verificando conexión...")
            return self._read_simulator()

        # Mapeo oficial de registros de telemetría de MUST PV1800 (48V):
        # Base 15201:
        # idx 0 (15201): Estado de trabajo (0=PowerOn, 1=Standby, 2=Line/Red, 3=Batería, 4=Falla)
        # idx 4 (15205): Voltaje de batería (x0.1 V)
        # idx 5 (15206): Porcentaje SOC (%)
        # idx 6 (15207): Potencia Solar Paneles (W)
        # idx 7 (15208): Voltaje Solar (x0.1 V)
        # idx 8 (15209): Potencia Carga Batería (W)
        # idx 9 (15210): Potencia Descarga Batería (W)
        # idx 10 (15211): Consumo Hogar (W)
        voltage = round(regs[4] * 0.1, 2)
        soc = float(regs[5]) if (0 < regs[5] <= 100) else self._estimate_soc_from_voltage(voltage)
        pv_power = float(regs[6])
        charge_w = float(regs[8])
        discharge_w = float(regs[9])
        load_w = float(regs[10])

        net_batt_w = round(charge_w - discharge_w, 1)
        status = self._determine_status(net_batt_w)

        now = datetime.now(timezone.utc)
        threshold = float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0"))

        return SolarTelemetry(
            timestamp=now.isoformat(),
            epoch_ms=int(now.timestamp() * 1000),
            battery_voltage=voltage,
            battery_soc=soc,
            pv_power_w=pv_power,
            battery_power_w=net_batt_w,
            battery_charge_w=charge_w,
            battery_discharge_w=discharge_w,
            load_power_w=load_w,
            status=status,
            is_critical=(soc < threshold),
            source_mode="MUST_WIFI_PLUG",
        )

    def _estimate_soc_from_voltage(self, voltage: float) -> float:
        soc = ((voltage - self.v_min) / (self.v_max - self.v_min)) * 100.0
        return round(max(0.0, min(100.0, soc)), 1)

    def _determine_status(self, net_battery_power_w: float) -> str:
        if net_battery_power_w > 20.0:
            return "cargando"
        elif net_battery_power_w < -20.0:
            return "descargando"
        return "en_reposo"

    def _read_modbus_rtu(self) -> SolarTelemetry:
        """
        Lee registros Holding/Input estándar vía Modbus RTU usando pymodbus.
        Compatible con inversores Growatt, Victron, Deye, Must y Voltronic/Axpert.
        """
        from pymodbus.client import ModbusSerialClient

        client = ModbusSerialClient(
            port=self.serial_port,
            baudrate=self.baudrate,
            bytesize=8,
            parity="N",
            stopbits=1,
            timeout=1.5,
        )
        if not client.connect():
            raise ConnectionError(f"No se pudo abrir el puerto serial Modbus {self.serial_port}")

        try:
            # Ejemplo estándar de registros Modbus (ajustable según mapa de registros del inversor):
            # Reg 0: Voltaje Batería (x0.01V o x0.1V)
            # Reg 1: SOC Batería (%)
            # Reg 2: Potencia Solar PV (W)
            # Reg 3: Potencia Carga Batería (W)
            # Reg 4: Potencia Descarga Batería (W)
            # Reg 5: Potencia Consumo Casa (W)
            rr = client.read_input_registers(address=0, count=6, slave=self.slave_id)
            if rr.isError():
                raise IOError(f"Error Modbus RTU: {rr}")

            regs = rr.registers
            voltage = round(regs[0] * 0.1, 2)
            soc = float(regs[1]) if 0 < regs[1] <= 100 else self._estimate_soc_from_voltage(voltage)
            pv_power = float(regs[2])
            charge_w = float(regs[3])
            discharge_w = float(regs[4])
            load_w = float(regs[5])
            net_batt_w = round(charge_w - discharge_w, 1)
            status = self._determine_status(net_batt_w)

            now = datetime.now(timezone.utc)
            threshold = float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0"))
            return SolarTelemetry(
                timestamp=now.isoformat(),
                epoch_ms=int(now.timestamp() * 1000),
                battery_voltage=voltage,
                battery_soc=soc,
                pv_power_w=pv_power,
                battery_power_w=net_batt_w,
                battery_charge_w=charge_w,
                battery_discharge_w=discharge_w,
                load_power_w=load_w,
                status=status,
                is_critical=(soc < threshold),
                source_mode="MODBUS_RTU",
            )
        finally:
            client.close()

    def _read_esp32_bridge(self) -> SolarTelemetry:
        """
        Lee JSON en tiempo real desde un puente ESP32 conectado al puerto RS232/RS485
        del inversor en la red Wi-Fi local.
        """
        with socket.create_connection((self.esp32_host, self.esp32_port), timeout=1.5) as sock:
            sock.sendall(b"GET_TELEMETRY\n")
            raw = sock.recv(1024).decode("utf-8").strip()
            data = json.loads(raw)

        voltage = float(data["battery_voltage"])
        soc = float(data.get("battery_soc", self._estimate_soc_from_voltage(voltage)))
        pv_power = float(data.get("pv_power_w", 0.0))
        charge_w = float(data.get("battery_charge_w", 0.0))
        discharge_w = float(data.get("battery_discharge_w", 0.0))
        load_w = float(data.get("load_power_w", 0.0))
        net_batt_w = round(charge_w - discharge_w, 1)
        status = self._determine_status(net_batt_w)

        now = datetime.now(timezone.utc)
        threshold = float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0"))
        return SolarTelemetry(
            timestamp=now.isoformat(),
            epoch_ms=int(now.timestamp() * 1000),
            battery_voltage=round(voltage, 2),
            battery_soc=round(soc, 1),
            pv_power_w=round(pv_power, 1),
            battery_power_w=net_batt_w,
            battery_charge_w=round(charge_w, 1),
            battery_discharge_w=round(discharge_w, 1),
            load_power_w=round(load_w, 1),
            status=status,
            is_critical=(soc < threshold),
            source_mode="ESP32_TCP",
        )

    def _read_simulator(self) -> SolarTelemetry:
        """
        Generador de telemetría solar realista para desarrollo, pruebas de estrés
        y demostración en vivo.
        """
        now_local = datetime.now()
        hour_float = now_local.hour + now_local.minute / 60.0 + now_local.second / 3600.0

        # Generación solar realista según hora del día + ondulación suave en tiempo real
        wave = math.sin(time.time() / 15.0)
        if 6.5 <= hour_float <= 18.5:
            sun_factor = math.sin(math.pi * (hour_float - 6.5) / 12.0)
            pv_power = max(0.0, 2200.0 * (sun_factor ** 1.3) + 180.0 * wave + random.uniform(-25, 25))
        else:
            # Fuera de horario solar, permitir una pequeña simulación o cero
            pv_power = max(0.0, 650.0 * (wave + 0.6) + random.uniform(-15, 15))

        load_w = max(120.0, 520.0 + 190.0 * math.cos(time.time() / 22.0) + random.uniform(-20, 20))
        net_batt_w = round(pv_power - load_w, 1)

        charge_w = round(max(0.0, net_batt_w), 1)
        discharge_w = round(max(0.0, -net_batt_w), 1)

        # Actualizar SOC suavemente
        self._sim_soc += (net_batt_w / 18000.0)
        self._sim_soc = max(24.0, min(99.5, self._sim_soc))
        soc = round(self._sim_soc, 1)

        voltage = round(
            self.v_min + (soc / 100.0) * (self.v_max - self.v_min) + (0.25 if net_batt_w > 0 else -0.25),
            2,
        )
        status = self._determine_status(net_batt_w)

        now_utc = datetime.now(timezone.utc)
        threshold = float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0"))
        return SolarTelemetry(
            timestamp=now_utc.isoformat(),
            epoch_ms=int(now_utc.timestamp() * 1000),
            battery_voltage=voltage,
            battery_soc=soc,
            pv_power_w=round(pv_power, 1),
            battery_power_w=net_batt_w,
            battery_charge_w=charge_w,
            battery_discharge_w=discharge_w,
            load_power_w=round(load_w, 1),
            status=status,
            is_critical=(soc < threshold),
            source_mode="SIMULATOR",
        )


class SolarBackendService:
    """Orquestador principal del servidor local en MacBook."""

    def __init__(self):
        self.running = True
        self.mode = os.getenv("CONNECTION_MODE", "SIMULATOR")
        self.poll_interval = float(os.getenv("POLL_INTERVAL_SECONDS", "1.5"))
        self.mqtt_host = os.getenv("MQTT_BROKER_HOST", "127.0.0.1")
        self.mqtt_port = int(os.getenv("MQTT_BROKER_PORT", "1883"))
        self.topic_telemetry = os.getenv("MQTT_TOPIC_TELEMETRY", "hogar/solar/telemetria")
        self.topic_history = os.getenv("MQTT_TOPIC_HISTORY", "hogar/solar/historial_24h")
        self.topic_alert = os.getenv("MQTT_TOPIC_ALERT", "hogar/solar/alerta")
        self.topic_stats = "hogar/solar/estadisticas"

        self.db = LocalHistoryDB(BASE_DIR / "solar_history.db")
        self.reader = InverterReader(self.mode)
        self.alert_manager = CriticalAlertManager(
            threshold_soc=float(os.getenv("CRITICAL_SOC_THRESHOLD", "30.0")),
            cooldown_sec=int(os.getenv("ALERT_COOLDOWN_SECONDS", "900")),
        )

        self.tariff_cop = float(self.db.get_meta("tariff_cop", "850.0") or "850.0")
        self.weekly_report_recipient = self.db.get_meta(
            "weekly_report_recipient",
            os.getenv("WEEKLY_REPORT_PHONE", ""),
        )
        self._last_weekly_report_date = ""

        # Cliente MQTT local (Compatible con paho-mqtt v2)
        self.mqtt_client = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id="macbook_solar_publisher",
            clean_session=False,
        )
        self.mqtt_client.on_connect = self._on_mqtt_connect
        self.mqtt_client.on_disconnect = self._on_mqtt_disconnect
        self.mqtt_client.on_message = self._on_mqtt_message
        self.mqtt_client.reconnect_delay_set(min_delay=1, max_delay=10)

        # Cliente MQTT en la nube (opcional: HiveMQ Cloud / EMQX TLS para acceso remoto)
        self.cloud_mqtt_client: Optional[mqtt.Client] = None
        self.cloud_connected = False
        self.cloud_config = self._load_cloud_config()

        self._last_history_save_time = 0.0
        self._last_history_publish_time = 0.0
        self._last_cloud_history_publish_time = 0.0
        self._last_cloud_telemetry_time = 0.0
        self._last_cloud_stats_time = 0.0
        self._last_cloud_soc: Optional[float] = None
        self._last_stats_publish_time = 0.0
        self._last_telemetry_integrate_time = time.time()
        self._live_extra_pv_kwh = 0.0
        self._live_extra_load_kwh = 0.0

    def _load_cloud_config(self) -> Dict[str, Any]:
        env_host = os.getenv("CLOUD_MQTT_HOST", "").strip()
        if env_host:
            return {
                "host": env_host,
                "port": int(os.getenv("CLOUD_MQTT_PORT", "8883") or "8883"),
                "user": os.getenv("CLOUD_MQTT_USER", "").strip(),
                "pass": os.getenv("CLOUD_MQTT_PASS", "").strip(),
                "tls": os.getenv("CLOUD_MQTT_TLS", "true").lower() == "true",
            }
        raw_meta = self.db.get_meta("cloud_mqtt_config", "")
        if raw_meta:
            try:
                cfg = json.loads(raw_meta)
                if isinstance(cfg, dict) and str(cfg.get("host", "")).strip():
                    return {
                        "host": str(cfg.get("host", "")).strip(),
                        "port": int(cfg.get("port", 8883) or 8883),
                        "user": str(cfg.get("user", "")).strip(),
                        "pass": str(cfg.get("pass", "")).strip(),
                        "tls": bool(cfg.get("tls", True)),
                    }
            except Exception as exc:
                logger.warning(f"No se pudo leer cloud_mqtt_config de BD: {exc}")
        return {"host": "", "port": 8883, "user": "", "pass": "", "tls": True}

    def _connect_cloud_mqtt(self) -> None:
        self._disconnect_cloud_mqtt()
        host = str(self.cloud_config.get("host", "")).strip()
        if not host:
            return
        port = int(self.cloud_config.get("port", 8883) or 8883)
        user = str(self.cloud_config.get("user", "")).strip()
        password = str(self.cloud_config.get("pass", "")).strip()
        use_tls = bool(self.cloud_config.get("tls", True))

        client = mqtt.Client(
            mqtt.CallbackAPIVersion.VERSION2,
            client_id=f"macbook_solar_cloud_{os.getpid()}",
            clean_session=True,
        )
        if user:
            client.username_pw_set(user, password or None)
        if use_tls:
            try:
                import certifi
                ca_path = certifi.where()
            except Exception:
                ca_path = None
            client.tls_set(
                ca_certs=ca_path,
                cert_reqs=ssl.CERT_REQUIRED,
                tls_version=ssl.PROTOCOL_TLS,
            )
        client.on_connect = self._on_cloud_mqtt_connect
        client.on_disconnect = self._on_cloud_mqtt_disconnect
        client.on_message = self._on_mqtt_message
        client.reconnect_delay_set(min_delay=2, max_delay=30)

        self.cloud_mqtt_client = client
        try:
            client.connect_async(host, port, keepalive=30)
            client.loop_start()
            logger.info(f"Iniciando puente MQTT hacia la nube {host}:{port} (TLS={use_tls})...")
        except Exception as exc:
            logger.warning(f"No se pudo iniciar cliente MQTT en la nube ({host}:{port}): {exc}")

    def _disconnect_cloud_mqtt(self) -> None:
        self.cloud_connected = False
        old = self.cloud_mqtt_client
        self.cloud_mqtt_client = None
        if old is not None:
            try:
                old.loop_stop()
                old.disconnect()
            except Exception:
                pass

    def _publish_all(
        self,
        topic: str,
        payload: str,
        qos: int = 1,
        retain: bool = False,
        include_cloud: bool = True,
    ) -> None:
        try:
            self.mqtt_client.publish(topic, payload, qos=qos, retain=retain)
        except Exception as exc:
            logger.debug(f"Error publicando en broker local ({topic}): {exc}")

        if include_cloud and self.cloud_mqtt_client is not None and self.cloud_connected:
            try:
                self.cloud_mqtt_client.publish(topic, payload, qos=qos, retain=retain)
            except Exception as exc:
                logger.debug(f"Error publicando en broker nube ({topic}): {exc}")

    def _on_mqtt_connect(self, client, userdata, flags, reason_code, properties):
        if reason_code == 0:
            logger.info(f"Conectado exitosamente al Broker MQTT local en {self.mqtt_host}:{self.mqtt_port}")
            # Suscribirse a comandos desde la app móvil (ej. solicitud de historial o prueba de alerta)
            client.subscribe("hogar/solar/comando", qos=1)
            self._publish_24h_history(include_cloud=False)
            self._publish_energy_stats(include_cloud=False)
        else:
            logger.error(f"Fallo al conectar a MQTT local, código: {reason_code}")

    def _on_mqtt_disconnect(self, client, userdata, flags, reason_code, properties):
        logger.warning(f"Desconectado del Broker MQTT local (código: {reason_code}). Reintentando automáticamente...")

    def _on_cloud_mqtt_connect(self, client, userdata, flags, reason_code, properties):
        if reason_code == 0:
            self.cloud_connected = True
            host = self.cloud_config.get("host", "")
            port = self.cloud_config.get("port", 8883)
            logger.info(f"☁️ Conectado al Broker MQTT en la nube: {host}:{port}")
            client.subscribe("hogar/solar/comando", qos=1)
            self._publish_24h_history(include_cloud=True)
            self._publish_energy_stats(include_cloud=True)
        else:
            self.cloud_connected = False
            logger.error(f"Fallo al conectar al Broker MQTT nube, código: {reason_code}")

    def _on_cloud_mqtt_disconnect(self, client, userdata, flags, reason_code, properties):
        self.cloud_connected = False
        logger.warning(f"Desconectado del Broker MQTT nube (código: {reason_code}). Reintentando...")

    def _on_mqtt_message(self, client, userdata, msg):
        """Permite a la app Flutter pedir el historial bajo demanda o simular una alerta crítica."""
        try:
            payload = msg.payload.decode("utf-8").strip()
            from_cloud = (client is self.cloud_mqtt_client)
            logger.info(f"Comando recibido en {msg.topic} ({'Nube' if from_cloud else 'Local'}): {payload}")
            if payload in ("GET_HISTORY", "GET_STATS"):
                if payload == "GET_HISTORY":
                    self._publish_24h_history(include_cloud=from_cloud)
                self._publish_energy_stats(include_cloud=from_cloud)
            elif payload.startswith("SET_THRESHOLD:"):
                new_val = float(payload.split(":", 1)[1])
                new_val = max(5.0, min(95.0, new_val))
                os.environ["CRITICAL_SOC_THRESHOLD"] = str(new_val)
                self.alert_manager.threshold_soc = new_val
                logger.info(f"Umbral de alerta de batería actualizado a {new_val:.1f}% desde la App.")
            elif payload.startswith("SET_REPORT_CONFIG:"):
                cfg = json.loads(payload.split(":", 1)[1])
                if "phone" in cfg:
                    self.weekly_report_recipient = str(cfg["phone"]).strip()
                    self.db.set_meta("weekly_report_recipient", self.weekly_report_recipient)
                if "tariff" in cfg:
                    self.tariff_cop = max(50.0, float(cfg["tariff"]))
                    self.db.set_meta("tariff_cop", str(self.tariff_cop))
                logger.info(
                    f"Configuración de informe actualizada: Tel/ID={self.weekly_report_recipient}, Tarifa=${self.tariff_cop} COP"
                )
                self._publish_energy_stats()
            elif payload.startswith("SET_CLOUD_CONFIG:"):
                cfg = json.loads(payload.split(":", 1)[1])
                host = str(cfg.get("host", "")).strip()
                port = int(cfg.get("port", 8883) or 8883)
                user = str(cfg.get("user", "")).strip()
                password = str(cfg.get("pass", "")).strip()
                use_tls = bool(cfg.get("tls", True))
                clean_cfg = {
                    "host": host,
                    "port": port,
                    "user": user,
                    "pass": password,
                    "tls": use_tls,
                }
                self.db.set_meta("cloud_mqtt_config", json.dumps(clean_cfg))
                if not os.getenv("CLOUD_MQTT_HOST", "").strip():
                    self.cloud_config = clean_cfg
                    if host:
                        self._connect_cloud_mqtt()
                    else:
                        self._disconnect_cloud_mqtt()
                logger.info(f"☁️ Configuración MQTT Nube actualizada desde App: {host or '(desactivado)'}:{port}")
            elif payload == "TEST_CRITICAL_ALERT":
                # Permite probar el sistema de alerta crítica desde la app móvil
                sample = self.reader.read_telemetry()
                sample.battery_soc = max(1.0, self.alert_manager.threshold_soc - 3.5)
                sample.status = "descargando"
                sample.battery_power_w = -1450.0
                sample.battery_discharge_w = 1450.0
                sample.load_power_w = 1450.0
                sample.is_critical = True
                self.alert_manager.last_alert_time = 0.0
                self.alert_manager.check_and_trigger(
                    sample,
                    self.mqtt_client,
                    self.topic_alert,
                    publish_fn=self._publish_all,
                    force=True,
                )
        except Exception as exc:
            logger.error(f"Error procesando comando MQTT: {exc}")

    def _get_today_cloud_summary(self) -> Dict[str, Any]:
        if self.mode != "SMARTESS_CLOUD":
            return {}
        cloud_client = self.reader.get_smartess_client() if self.mode == "SMARTESS_CLOUD" else None
        if cloud_client is None:
            return {}
        daily_totals = getattr(cloud_client, "daily_cloud_totals", None) or {}
        if daily_totals:
            self.db.upsert_cloud_daily_totals(daily_totals, tariff_cop=self.tariff_cop)
        today_str = datetime.now().strftime("%Y-%m-%d")
        return daily_totals.get(today_str, {})

    def _publish_24h_history(self, include_cloud: bool = True) -> None:
        if self.mode == "SMARTESS_CLOUD":
            cloud_client = self.reader.get_smartess_client() if self.mode == "SMARTESS_CLOUD" else None
            if cloud_client is not None:
                cached = getattr(cloud_client, "_cached_24h_history", None)
                if cached:
                    self.db.bulk_upsert_cloud_history(cached)
        history_points = self.db.get_last_24h_downsampled(max_points=500)
        payload = json.dumps(
            {
                "generated_at": datetime.now(timezone.utc).isoformat(),
                "count": len(history_points),
                "points": history_points,
            }
        )
        # Publicar con retain=True para que cualquier celular que abra la app
        # reciba instantáneamente la curva de las últimas 24 horas
        self._publish_all(
            self.topic_history,
            payload,
            qos=1,
            retain=True,
            include_cloud=include_cloud,
        )
        logger.info(f"Historial de 24h publicado en {self.topic_history} ({len(history_points)} puntos)")

    def _publish_energy_stats(self, quiet: bool = False, include_cloud: bool = True) -> None:
        today_cloud = self._get_today_cloud_summary()
        stats = self.db.get_energy_stats(
            tariff_cop=self.tariff_cop,
            live_extra_pv_kwh=self._live_extra_pv_kwh,
            live_extra_load_kwh=self._live_extra_load_kwh,
            cloud_pv_today=float(today_cloud.get("pv_energy_kwh", 0.0)),
            cloud_load_today=float(today_cloud.get("load_energy_kwh", 0.0)),
            cloud_start_time=str(today_cloud.get("solar_start_time", "")),
        )
        payload = json.dumps(stats)
        self._publish_all(
            self.topic_stats,
            payload,
            qos=1,
            retain=True,
            include_cloud=include_cloud,
        )
        if not quiet:
            logger.info(
                f"Estadísticas publicadas en {self.topic_stats}: "
                f"Hoy Load={stats['day']['load_energy_kwh']:.2f} kWh | "
                f"PV={stats['day']['pv_energy_kwh']:.2f} kWh | "
                f"Ahorro=${int(stats['day']['savings_cop']):,} COP"
            )

    def _check_weekly_report_schedule(self) -> None:
        """
        Envía automáticamente el reporte semanal consolidado todos los domingos a las 8:00 PM (20:00).
        """
        now = datetime.now()
        # weekday() == 6 es Domingo, hora >= 20 es 8:00 PM en adelante
        today_date_str = now.strftime("%Y-%m-%d")
        if now.weekday() == 6 and now.hour == 20:
            last_sent = self._last_weekly_report_date or self.db.get_meta("last_weekly_report_date", "")
            if last_sent != today_date_str:
                self._last_weekly_report_date = today_date_str
                self.db.set_meta("last_weekly_report_date", today_date_str)
                self._dispatch_weekly_summary_report(today_date_str)

    def _dispatch_weekly_summary_report(self, date_str: str = "") -> None:
        today_cloud = self._get_today_cloud_summary()
        stats = self.db.get_energy_stats(
            tariff_cop=self.tariff_cop,
            live_extra_pv_kwh=self._live_extra_pv_kwh,
            live_extra_load_kwh=self._live_extra_load_kwh,
            cloud_pv_today=float(today_cloud.get("pv_energy_kwh", 0.0)),
            cloud_load_today=float(today_cloud.get("load_energy_kwh", 0.0)),
            cloud_start_time=str(today_cloud.get("solar_start_time", "")),
        )
        week = stats.get("week", {})
        pv_kwh = week.get("pv_energy_kwh", 0.0)
        load_kwh = week.get("load_energy_kwh", 0.0)
        savings = week.get("savings_cop", 0.0)
        cov = week.get("solar_coverage_percent", 100.0)

        report_msg = (
            f"📊 *REPORTE SEMANAL SOLAR (DOMINGO 8:00 PM)*\n\n"
            f"🌞 Generación Solar: *{pv_kwh:.2f} kWh*\n"
            f"🏠 Consumo Atendido: *{load_kwh:.2f} kWh*\n"
            f"💰 Ahorro Estimado: *${int(savings):,} COP*\n"
            f"🌿 Cobertura Solar: *{cov:.1f}%*\n"
            f"⚡ Tarifa Base: *${int(self.tariff_cop)} COP/kWh*\n\n"
            f"¡Excelente semana de autosuficiencia energética!"
        )

        # Publicar en MQTT (local + nube) para que la app Android notifique y abra el PDF directo
        weekly_payload = json.dumps(
            {
                "date_str": date_str or datetime.now().strftime("%Y-%m-%d"),
                "generated_at_ms": int(time.time() * 1000),
                "tariff_cop": self.tariff_cop,
                "week": week,
                "daily_breakdown": stats.get("daily_breakdown", [])[-7:],
            }
        )
        self._publish_all("hogar/solar/reporte_semanal", weekly_payload, qos=1, retain=True)
        logger.info(f"📊 Reporte semanal dominical publicado en MQTT y canales configurados:\n{report_msg}")

        # Enviar vía Telegram si el bot tiene credenciales reales configuradas
        tg_token = self.alert_manager.telegram_token
        target_chat = self.weekly_report_recipient if (self.weekly_report_recipient and not self.weekly_report_recipient.startswith("+")) else self.alert_manager.telegram_chat_id
        if tg_token and not tg_token.startswith("123456789:") and target_chat and not target_chat.startswith("-100123456"):
            try:
                requests.post(
                    f"https://api.telegram.org/bot{tg_token}/sendMessage",
                    json={"chat_id": target_chat, "text": report_msg, "parse_mode": "Markdown"},
                    timeout=8,
                )
            except Exception as e:
                logger.error(f"Fallo enviando reporte semanal a Telegram: {e}")

        # Enviar vía CallMeBot / WhatsApp si hay teléfono y apikey real configurada
        callmebot_key = os.getenv("CALLMEBOT_APIKEY", "").strip()
        if self.weekly_report_recipient and self.weekly_report_recipient.startswith("+") and callmebot_key and callmebot_key != "123456":
            try:
                phone_clean = self.weekly_report_recipient.replace("+", "").strip()
                requests.get(
                    "https://api.callmebot.com/whatsapp.php",
                    params={
                        "phone": phone_clean,
                        "text": report_msg.replace("*", ""),
                        "apikey": callmebot_key,
                    },
                    timeout=8,
                )
            except Exception as e:
                logger.error(f"Fallo enviando reporte semanal por WhatsApp CallMeBot: {e}")

    def _sync_real_cloud_history_once(self) -> None:
        """Sincroniza el historial real de 24h del inversor en segundo plano al iniciar."""
        try:
            if self.mode == "SMARTESS_CLOUD":
                self.reader.read_telemetry()
                cloud_client = self.reader.get_smartess_client() if self.mode == "SMARTESS_CLOUD" else None
                if cloud_client is not None:
                    real_points = cloud_client.fetch_real_24h_history()
                    if real_points:
                        self.db.bulk_upsert_cloud_history(real_points)
                        logger.info(f"Sincronizados {len(real_points)} puntos históricos reales de 24h desde Casa_Falla.")
                        self._publish_24h_history()
                        self._publish_energy_stats()
        except Exception as e:
            logger.warning(f"No se pudo sincronizar historial 24h inicial de nube: {e}")

    def start(self) -> None:
        logger.info(f"Iniciando Servicio Solar Local en modo: {self.mode}")
        while self.running:
            try:
                self.mqtt_client.connect(self.mqtt_host, self.mqtt_port, keepalive=30)
                self.mqtt_client.loop_start()
                break
            except Exception as exc:
                logger.warning(f"Esperando al broker Mosquitto en {self.mqtt_host}:{self.mqtt_port} ({exc})...")
                time.sleep(3)

        if self.cloud_config.get("host"):
            self._connect_cloud_mqtt()

        import threading
        threading.Thread(target=self._sync_real_cloud_history_once, daemon=True).start()

        while self.running:
            loop_start = time.time()
            try:
                now = time.time()
                telemetry = self.reader.read_telemetry()
                payload_str = json.dumps(asdict(telemetry))

                # Red local: cada 1s para latencia cero.
                # Nube EMQX: cada 5s (o inmediato si es crítico o cambia SOC >= 0.5%) para no agotar 1 GB/mes.
                soc_changed = (
                    self._last_cloud_soc is not None
                    and abs(telemetry.battery_soc - self._last_cloud_soc) >= 0.5
                )
                push_cloud_telemetry = (
                    (now - self._last_cloud_telemetry_time) >= 5.0
                    or telemetry.is_critical
                    or soc_changed
                )
                if push_cloud_telemetry:
                    self._last_cloud_telemetry_time = now
                    self._last_cloud_soc = telemetry.battery_soc

                # Publicar lectura en tiempo real (QoS 1 y retain=True para estado inmediato)
                self._publish_all(
                    self.topic_telemetry,
                    payload_str,
                    qos=1,
                    retain=True,
                    include_cloud=push_cloud_telemetry,
                )

                # Solo alertar, integrar kWh y guardar historial cuando la telemetría es fresca
                if not telemetry.is_stale:
                    self.alert_manager.check_and_trigger(
                        telemetry,
                        self.mqtt_client,
                        self.topic_alert,
                        publish_fn=self._publish_all,
                    )

                    dt_h = max(0.0, min(15.0, now - self._last_telemetry_integrate_time)) / 3600.0
                    self._last_telemetry_integrate_time = now
                    self._live_extra_pv_kwh += (telemetry.pv_power_w * dt_h) / 1000.0
                    self._live_extra_load_kwh += (telemetry.load_power_w * dt_h) / 1000.0

                    # Guardar muestra en base de datos SQLite cada 15 segundos
                    if (now - self._last_history_save_time) >= 15.0:
                        self.db.insert_sample(telemetry)
                        self._last_history_save_time = now
                        self._live_extra_pv_kwh = 0.0
                        self._live_extra_load_kwh = 0.0
                else:
                    self._last_telemetry_integrate_time = now

                # Publicar estadísticas en vivo cada 5s en local y cada 60s en la nube
                if (now - self._last_stats_publish_time) >= 5.0:
                    push_cloud_stats = (now - self._last_cloud_stats_time) >= 60.0
                    if push_cloud_stats:
                        self._last_cloud_stats_time = now
                    self._publish_energy_stats(
                        quiet=True,
                        include_cloud=push_cloud_stats,
                    )
                    self._last_stats_publish_time = now

                if (now - self._last_history_publish_time) >= 60.0:
                    push_cloud_history = (now - self._last_cloud_history_publish_time) >= 900.0
                    self._publish_24h_history(include_cloud=push_cloud_history)
                    if push_cloud_history:
                        self._last_cloud_history_publish_time = now
                    self._publish_energy_stats(quiet=False, include_cloud=push_cloud_history)
                    self._check_weekly_report_schedule()
                    self._last_history_publish_time = now

            except Exception as exc:
                logger.error(f"Error en ciclo de lectura del inversor: {exc}")

            elapsed = time.time() - loop_start
            sleep_for = max(0.1, self.poll_interval - elapsed)
            time.sleep(sleep_for)

    def stop(self, *args) -> None:
        logger.info("Deteniendo Servicio Solar Local de forma segura...")
        self.running = False
        self._disconnect_cloud_mqtt()
        try:
            self.mqtt_client.loop_stop()
            self.mqtt_client.disconnect()
        except Exception:
            pass
        sys.exit(0)


if __name__ == "__main__":
    service = SolarBackendService()
    signal.signal(signal.SIGINT, service.stop)
    signal.signal(signal.SIGTERM, service.stop)
    service.start()
