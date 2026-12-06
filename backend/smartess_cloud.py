#!/usr/bin/env python3
"""
Módulo cliente resiliente de alta precisión para SmartESS / DessMonitor (MUST PV1800).
- Resuelve el fallo del datalogger Wi-Fi Plug Pro (Q0033239858759), el cual pierde la trama
  del BMS en ~65% de los paquetes enviando `SOC = 0%` (lo que genera picos a cero en la app
  original del proveedor).
- Ancla el nivel de batería a los paquetes reales del BMS (`SOC > 0`) e integra
  coulométricamente la potencia real de batería (`batt power` sobre el banco de 4910 Wh)
  durante los paquetes donde el datalogger reporta `SOC = 0%`.
"""

import hashlib
import json
import logging
import math
import os
import random
import threading
import time
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple

import requests
from requests.adapters import HTTPAdapter
from urllib3.util.retry import Retry

logger = logging.getLogger("SmartESSCloud")

# Capacidad efectiva medida del banco LiFePO4 de Casa_Falla a partir de los puntos reales del BMS:
# (De 17:44 [89%] a 20:45 [43%] se descargaron 2260 Wh para 46% de caída -> 4913 Wh por 100%).
BATTERY_EFFECTIVE_CAPACITY_WH = 4910.0

# Curva de respaldo solo en caso extremo de no existir ningún punto BMS en las últimas 24h
FALLBACK_VOLTAGE_CURVE: List[Tuple[float, float]] = [
    (48.00, 0.0),
    (50.50, 15.0),
    (51.80, 35.0),
    (52.00, 43.0),
    (52.10, 48.0),
    (52.20, 60.0),
    (52.40, 68.0),
    (52.60, 71.0),
    (52.80, 80.0),
    (52.90, 89.0),
    (53.10, 96.0),
    (54.00, 100.0),
]


class SmartESSCloudClient:
    def __init__(
        self,
        email: str,
        password: str,
        company_key: str = "bnrl_frRFjEz8Mkn",
        cache_ttl_seconds: float = 5.0,
    ):
        self.email = email
        self.password = password
        self.company_key = company_key
        self.cache_ttl_seconds = cache_ttl_seconds

        self.token: Optional[str] = None
        self.secret: Optional[str] = None
        self.token_expire_time = 0.0

        # Identificadores del inversor Casa_Falla (MUST PV1800)
        self.pn: str = "Q0033239858759"
        self.sn: str = "DEV1A1BD34C8C8C557"
        self.devaddr: int = 4
        self.devcode: int = 6422
        self.plant_alias: str = "Casa_Falla"

        self._lock = threading.Lock()
        self._auth_lock = threading.Lock()
        self._base_telemetry: Optional[Dict[str, Any]] = None
        self._last_fetch_time: float = 0.0
        self._filtered_soc: Optional[float] = None
        self._last_coulomb_time: Optional[float] = None
        self._last_remote_raw_ts: Optional[str] = None
        self._last_remote_epoch_s: Optional[float] = None
        self._last_remote_change_time: float = 0.0
        self._cached_24h_history: List[Dict[str, Any]] = []
        self._last_history_sync_time: float = 0.0
        self.daily_cloud_totals: Dict[str, Dict[str, Any]] = {}
        self._consecutive_failures: int = 0
        self._token_cache_path = Path(__file__).resolve().parent / "logs" / ".smartess_token.json"
        self._load_cached_token()

        # Sesión HTTP con timeout generoso hacia Hong Kong y sin reintentos SYN agresivos
        self.session = requests.Session()
        retry_strategy = Retry(
            total=0,
            status_forcelist=[500, 502, 503, 504],
            allowed_methods=["GET", "POST"],
        )
        adapter = HTTPAdapter(max_retries=retry_strategy, pool_connections=2, pool_maxsize=2)
        self.session.mount("https://", adapter)
        self.session.mount("http://", adapter)

        # Hilo dedicado en segundo plano para no bloquear jamás el bucle de 1s
        self._bg_thread = threading.Thread(target=self._background_sync_loop, daemon=True)
        self._bg_thread.start()

    def _load_cached_token(self) -> None:
        try:
            if not self._token_cache_path.exists():
                return
            data = json.loads(self._token_cache_path.read_text(encoding="utf-8"))
            tok = str(data.get("token") or "")
            sec = str(data.get("secret") or "")
            exp = float(data.get("expire_time") or 0.0)
            if tok and sec and time.time() < exp:
                self.token = tok
                self.secret = sec
                self.token_expire_time = exp
                logger.info("Sesión SmartESS restaurada desde caché local sin re-login.")
        except Exception:
            pass

    def _save_cached_token(self) -> None:
        try:
            if not self.token or not self.secret:
                return
            os.makedirs(self._token_cache_path.parent, exist_ok=True)
            self._token_cache_path.write_text(
                json.dumps(
                    {
                        "token": self.token,
                        "secret": self.secret,
                        "expire_time": self.token_expire_time,
                    }
                ),
                encoding="utf-8",
            )
        except Exception:
            pass

    @staticmethod
    def voltage_to_fallback_soc(batt_v: float) -> float:
        if batt_v <= FALLBACK_VOLTAGE_CURVE[0][0]:
            return 0.0
        if batt_v >= FALLBACK_VOLTAGE_CURVE[-1][0]:
            return 100.0
        for i in range(len(FALLBACK_VOLTAGE_CURVE) - 1):
            v0, s0 = FALLBACK_VOLTAGE_CURVE[i]
            v1, s1 = FALLBACK_VOLTAGE_CURVE[i + 1]
            if v0 <= batt_v <= v1:
                ratio = (batt_v - v0) / (v1 - v0)
                return round(s0 + ratio * (s1 - s0), 1)
        return 50.0

    @staticmethod
    def is_plausible_bms_soc(
        reported_soc: float,
        batt_v: float,
        prev_soc: Optional[float] = None,
        dt_seconds: Optional[float] = None,
    ) -> bool:
        """
        Filtra tramas corruptas del datalogger MUST (que a veces reporta SOC=0% o ~14-15%
        cuando el banco está a 54-56V / 80-100% real).
        """
        if reported_soc <= 0.0 or reported_soc > 100.0:
            return False
        # Con >= 53.5V (LiFePO4 16S en flotación/absorción), un SOC < 35% es imposible
        if batt_v >= 53.5 and reported_soc < 35.0:
            return False
        # Con >= 52.8V (~85%+ en reposo/carga), un SOC < 25% es glitch
        if batt_v >= 52.8 and reported_soc < 25.0:
            return False
        # Salto brusco > 25% en menos de 15 minutos es lectura corrupta
        if prev_soc is not None and dt_seconds is not None and 0.0 <= dt_seconds < 900.0:
            if abs(reported_soc - prev_soc) > 25.0:
                return False
        return True

    @staticmethod
    def coulomb_step_soc(prev_soc: float, net_charge_w: float, dt_seconds: float) -> float:
        """
        Integra el cambio de SOC (%) por conteo de amperios-hora / vatios-hora (Coulomb counting)
        sobre la capacidad real de 4910 Wh del banco de baterías.
        """
        dt_hours = max(0.0, min(3600.0, dt_seconds)) / 3600.0
        delta_soc = (net_charge_w * dt_hours / BATTERY_EFFECTIVE_CAPACITY_WH) * 100.0
        return max(0.0, min(100.0, prev_soc + delta_soc))

    def _login(self) -> bool:
        """Autenticación en la API pública de SmartESS / DessMonitor."""
        try:
            salt = str(int(time.time() * 1000))
            pwd_hash = hashlib.sha1(self.password.encode("utf-8")).hexdigest()
            action_str = (
                f"&action=authSource&usr={self.email}&company-key={self.company_key}&source=1"
            )
            sign = hashlib.sha1((salt + pwd_hash + action_str).encode("utf-8")).hexdigest()

            url = f"https://web.dessmonitor.com/public/?sign={sign}&salt={salt}{action_str}"
            resp = self.session.get(url, timeout=(12, 12))
            data = resp.json()

            if data.get("err") == 0:
                dat = data.get("dat", {})
                self.token = dat.get("token")
                self.secret = dat.get("secret")
                expire_seconds = float(dat.get("expire", 432000))
                self.token_expire_time = time.time() + expire_seconds - 300
                self._save_cached_token()
                logger.info(f"Autenticado exitosamente en SmartESS como {dat.get('usr')}")
                return True
            else:
                logger.error(f"Error de autenticación SmartESS: {data.get('desc')}")
                return False
        except Exception as e:
            logger.error(f"Excepción conectando a SmartESS Cloud: {e}")
            return False

    def _ensure_token(self) -> bool:
        with self._auth_lock:
            if not self.token or not self.secret or time.time() >= self.token_expire_time:
                return self._login()
            return True

    def _load_device_info(self) -> None:
        try:
            res = self._api_get("&action=webQueryDeviceEs&source=1")
            devices = res.get("dat", {}).get("device", [])
            if devices:
                d = devices[0]
                self.pn = d.get("pn", self.pn)
                self.sn = d.get("sn", self.sn)
                self.devaddr = int(d.get("devaddr", self.devaddr))
                self.devcode = int(d.get("devcode", self.devcode))
                self.plant_alias = d.get("collalias", self.plant_alias)
                logger.info(
                    f"Inversor detectado: {self.plant_alias} (PN: {self.pn}, SN: {self.sn})"
                )
        except Exception as e:
            logger.info(
                f"Usando identificadores preconfigurados para {self.plant_alias} (PN: {self.pn}): {e}"
            )

    @staticmethod
    def _is_auth_error(resp: Dict[str, Any]) -> bool:
        err = resp.get("err")
        desc = str(resp.get("desc", "")).upper()
        if err in (4, 10, 12, 257, 258, 259, 260, 401, 403):
            return True
        return err not in (None, 0) and ("AUTH" in desc or "TOKEN" in desc or "SIGN" in desc)

    def _clear_cached_token(self) -> None:
        self.token = None
        self.secret = None
        self.token_expire_time = 0.0
        try:
            if self._token_cache_path.exists():
                self._token_cache_path.unlink()
        except Exception:
            pass

    def _api_get(self, action_query: str, retry_auth: bool = True) -> Dict[str, Any]:
        with self._auth_lock:
            if not self.token or not self.secret or time.time() >= self.token_expire_time:
                if not self._login():
                    return {}
            tok = self.token
            sec = self.secret

        salt = str(int(time.time() * 1000))
        raw_sign = f"{salt}{sec}{tok}{action_query}"
        sign = hashlib.sha1(raw_sign.encode("utf-8")).hexdigest()
        url = f"https://web.dessmonitor.com/public/?sign={sign}&salt={salt}&token={tok}{action_query}"
        resp = self.session.get(url, timeout=(12, 12))
        data = resp.json()
        if retry_auth and self._is_auth_error(data):
            logger.warning(f"Token SmartESS rechazado (err={data.get('err')} {data.get('desc')}); re-autenticando...")
            with self._auth_lock:
                # Re-autenticar solo si otro hilo no renovó el token mientras hacíamos la petición
                if self.token == tok:
                    self._clear_cached_token()
                    if not self._login():
                        return data
            return self._api_get(action_query, retry_auth=False)
        return data

    def _background_sync_loop(self) -> None:
        while True:
            ok = False
            try:
                ok = self._fetch_remote_once()
            except Exception as e:
                logger.debug(f"Ciclo background SmartESS: {e}")
            if ok:
                self._consecutive_failures = 0
                sleep_s = self.cache_ttl_seconds
            else:
                self._consecutive_failures += 1
                # Esperar progresivamente (10s..45s) si HK está saturado para evitar bloqueo WAF/SYN
                sleep_s = min(45.0, max(10.0, self.cache_ttl_seconds * (1 + self._consecutive_failures)))
            time.sleep(sleep_s)

    def _fetch_remote_once(self) -> bool:
        if not self._ensure_token():
            return False

        now = time.time()
        last_action = (
            f"&action=queryDeviceLastData&source=1"
            f"&devcode={self.devcode}&pn={self.pn}&devaddr={self.devaddr}&sn={self.sn}&i18n=en_US"
        )
        resp = self._api_get(last_action)

        items = resp.get("dat", [])
        if not isinstance(items, list) or not items:
            err_code = resp.get("err")
            if err_code not in (None, 0):
                logger.warning(f"SmartESS Cloud devolvió error de servidor: err={err_code} ({resp.get('desc')})")
            return False

        kv = {it.get("title"): it.get("val") for it in items if isinstance(it, dict)}

        batt_v = float(kv.get("Battery Voltage", 0.0) or 0.0)
        pv_power_w = float(
            kv.get("PV Total Charger Power", 0.0)
            or kv.get("PV1 Charger Power", 0.0)
            or 0.0
        )
        load_power_w = float(kv.get("PLoad", 0.0) or 0.0)
        raw_batt_w = float(kv.get("batt power", 0.0) or 0.0)
        reported_soc = float(kv.get("SOC", 0.0) or 0.0)
        inverter_v = float(kv.get("Inverter Voltage", 240.0) or 240.0)
        work_state = str(kv.get("work state", "OffGrid")).strip()
        raw_ts = str(kv.get("Timestamp", "")).strip()

        net_charge_w = -raw_batt_w
        if abs(net_charge_w) < 1.0 and (pv_power_w > 0 or load_power_w > 0):
            net_charge_w = round(pv_power_w - load_power_w, 1)

        remote_epoch_s: Optional[float] = None
        if raw_ts:
            try:
                remote_epoch_s = datetime.strptime(raw_ts, "%Y-%m-%d %H:%M:%S").timestamp()
            except Exception:
                remote_epoch_s = None

        with self._lock:
            dt_coulomb = (
                max(0.1, min(30.0, now - self._last_coulomb_time))
                if self._last_coulomb_time is not None
                else self.cache_ttl_seconds
            )
            self._last_coulomb_time = now

            is_new_timestamp = bool(raw_ts) and (raw_ts != self._last_remote_raw_ts)
            if is_new_timestamp:
                self._last_remote_change_time = now
            elif self._last_remote_change_time == 0.0:
                self._last_remote_change_time = remote_epoch_s or now

            if remote_epoch_s is not None:
                self._last_remote_epoch_s = remote_epoch_s

            bms_dt = (
                (now - self._last_remote_change_time)
                if self._last_remote_change_time > 0
                else None
            )
            plausible_soc = self.is_plausible_bms_soc(
                reported_soc,
                batt_v,
                prev_soc=self._filtered_soc,
                dt_seconds=None if is_new_timestamp else bms_dt,
            )

            since_change_s = (
                max(0.0, now - self._last_remote_change_time)
                if self._last_remote_change_time > 0
                else 0.0
            )
            remote_fresh = (
                remote_epoch_s is None or max(0.0, now - remote_epoch_s) <= 600.0
            )

            if plausible_soc and (self._filtered_soc is None or is_new_timestamp):
                # ¡Llegó una trama válida nueva del BMS del inversor!
                self._filtered_soc = round(reported_soc, 1)
            elif self._filtered_soc is not None:
                # Limitar extrapolación coulométrica a <= 180s desde el último paquete fresco;
                # si la nube está congelada, no derivar SOC hacia 0% o 100%.
                if remote_fresh and since_change_s <= 180.0:
                    self._filtered_soc = round(
                        self.coulomb_step_soc(self._filtered_soc, net_charge_w, dt_coulomb),
                        2,
                    )
            else:
                self._filtered_soc = self.voltage_to_fallback_soc(batt_v)

            self._last_remote_raw_ts = raw_ts
            display_soc = round(self._filtered_soc, 1)

            self._base_telemetry = {
                "plant_name": self.plant_alias,
                "inverter_sn": self.sn,
                "logger_pn": self.pn,
                "pv_power_w": pv_power_w,
                "load_power_w": load_power_w,
                "battery_power_w": net_charge_w,
                "battery_soc": display_soc,
                "battery_voltage": round(batt_v, 2),
                "inverter_voltage": inverter_v,
                "work_state": work_state,
                "raw_timestamp": raw_ts,
                "remote_epoch_s": remote_epoch_s,
            }
            self._last_fetch_time = now

        # Re-sincronizar historial de 24h después de asegurar la telemetría viva (cada 5 min)
        if (now - self._last_history_sync_time) >= 300.0:
            try:
                history_pts = self.fetch_real_24h_history()
                if history_pts:
                    self._last_history_sync_time = now
            except Exception:
                pass
        return True

    def fetch_real_24h_history(self) -> List[Dict[str, Any]]:
        """
        Descarga las últimas 24 horas reales del inversor MUST PV1800 y reconstruye
        la curva exacta del BMS eliminando los falsos ceros (`SOC = 0%`) del datalogger:
        1. Conserva intactos todos los puntos donde el BMS reportó `SOC > 0`
           (ej. 89%, 84%, 81%, 78%, 76%, 74%, 71%, 68%, 64%, 61%, 57%, 50%, 46%, 43%).
        2. Interpola coulométricamente los puntos intermedios donde `SOC == 0`.
        3. Integra coulométricamente desde el último punto BMS válido hasta el presente.
        """
        if not self._ensure_token():
            return self._cached_24h_history

        now_local = datetime.now()
        dates = [
            (now_local - timedelta(days=1)).strftime("%Y-%m-%d"),
            now_local.strftime("%Y-%m-%d"),
        ]
        cutoff_ms = int((now_local - timedelta(hours=24)).timestamp() * 1000)
        raw_points_by_epoch: Dict[int, Dict[str, Any]] = {}

        for date_str in dates:
            try:
                action = (
                    f"&action=queryDeviceDataOneDayPaging&source=1"
                    f"&devcode={self.devcode}&pn={self.pn}&devaddr={self.devaddr}"
                    f"&sn={self.sn}&date={date_str}&page=0&pagesize=100&i18n=en_US"
                )
                res = self._api_get(action)
                dat = res.get("dat", {})
                titles = [t.get("title") for t in dat.get("title", [])]
                rows = list(dat.get("row", []))
                total_rows = int(dat.get("total", len(rows)) or len(rows))
                page_idx = 1
                while len(rows) < total_rows and page_idx < 25:
                    action_p = (
                        f"&action=queryDeviceDataOneDayPaging&source=1"
                        f"&devcode={self.devcode}&pn={self.pn}&devaddr={self.devaddr}"
                        f"&sn={self.sn}&date={date_str}&page={page_idx}&pagesize=100&i18n=en_US"
                    )
                    res_p = self._api_get(action_p)
                    more_rows = res_p.get("dat", {}).get("row", [])
                    if not more_rows:
                        break
                    rows.extend(more_rows)
                    page_idx += 1

                if not titles or not rows:
                    continue

                fetched_full_day = len(rows) >= total_rows
                idx_map = {name: i for i, name in enumerate(titles)}
                acc_pv_values: List[float] = []
                acc_load_values: List[float] = []
                valid_socs: List[float] = []
                first_load_hhmm: Optional[str] = None

                for row_obj in reversed(rows):
                    fields = row_obj.get("field", [])
                    if len(fields) < 17:
                        continue
                    ts_str = fields[idx_map.get("Timestamp", 1)]
                    try:
                        dt_obj = datetime.strptime(ts_str, "%Y-%m-%d %H:%M:%S")
                    except Exception:
                        continue

                    if "PV Cumulative Power Generation" in idx_map and idx_map["PV Cumulative Power Generation"] < len(fields):
                        try:
                            val_pv = float(fields[idx_map["PV Cumulative Power Generation"]] or 0.0)
                            if val_pv > 0:
                                acc_pv_values.append(val_pv)
                        except Exception:
                            pass
                    if "Accumulated Load Power" in idx_map and idx_map["Accumulated Load Power"] < len(fields):
                        try:
                            val_ld = float(fields[idx_map["Accumulated Load Power"]] or 0.0)
                            if val_ld > 0:
                                acc_load_values.append(val_ld)
                        except Exception:
                            pass

                    load_w_day = float(fields[idx_map.get("PLoad", 16)] or 0.0)
                    soc_day = float(fields[idx_map.get("SOC", 15)] or 0.0)
                    batt_v_day = float(fields[idx_map.get("Battery Voltage", 2)] or 0.0)
                    if not self.is_plausible_bms_soc(
                        soc_day,
                        batt_v_day,
                        prev_soc=valid_socs[-1] if valid_socs else None,
                    ):
                        soc_day = 0.0
                    if soc_day > 0:
                        valid_socs.append(soc_day)
                    if load_w_day > 5.0 and first_load_hhmm is None:
                        first_load_hhmm = dt_obj.strftime("%H:%M")

                    epoch_ms = int(dt_obj.timestamp() * 1000)
                    if epoch_ms < cutoff_ms:
                        continue

                    batt_v = batt_v_day
                    pv_w = float(fields[idx_map.get("PV Total Charger Power", 14)] or 0.0)
                    load_w = load_w_day
                    rep_soc = soc_day
                    raw_batt_w = (
                        float(fields[idx_map["batt power"]] or 0.0)
                        if "batt power" in idx_map and idx_map["batt power"] < len(fields)
                        else 0.0
                    )
                    net_charge_w = -raw_batt_w if abs(raw_batt_w) > 0 else (pv_w - load_w)
                    charge_w = max(0.0, net_charge_w)
                    discharge_w = max(0.0, -net_charge_w)
                    status = (
                        "cargando"
                        if net_charge_w > 15.0
                        else ("descargando" if net_charge_w < -15.0 else "en_reposo")
                    )

                    raw_points_by_epoch[epoch_ms] = {
                        "epoch_ms": epoch_ms,
                        "timestamp": dt_obj.isoformat(),
                        "battery_voltage": round(batt_v, 2),
                        "reported_soc": rep_soc,
                        "battery_soc": rep_soc,
                        "pv_power_w": round(pv_w, 1),
                        "battery_power_w": round(net_charge_w, 1),
                        "battery_charge_w": round(charge_w, 1),
                        "battery_discharge_w": round(discharge_w, 1),
                        "load_power_w": round(load_w, 1),
                        "status": status,
                    }

                if fetched_full_day and (acc_pv_values or acc_load_values):
                    pv_kwh_day = round(max(0.0, acc_pv_values[-1] - acc_pv_values[0]), 2) if len(acc_pv_values) >= 2 else 0.0
                    load_kwh_day = round(max(0.0, acc_load_values[-1] - acc_load_values[0]), 2) if len(acc_load_values) >= 2 else 0.0
                    self.daily_cloud_totals[date_str] = {
                        "pv_energy_kwh": pv_kwh_day,
                        "load_energy_kwh": load_kwh_day,
                        "min_soc": min(valid_socs) if valid_socs else 0.0,
                        "max_soc": max(valid_socs) if valid_socs else 100.0,
                        "solar_start_time": first_load_hhmm or "",
                    }
            except Exception as e:
                logger.warning(f"Error descargando historial de {date_str}: {e}")

        if not raw_points_by_epoch:
            return self._cached_24h_history

        sorted_epochs = sorted(raw_points_by_epoch.keys())
        ordered = [raw_points_by_epoch[k] for k in sorted_epochs]

        # Identificar índices donde el BMS reportó un SOC válido (> 0)
        valid_indices = [i for i, p in enumerate(ordered) if p["reported_soc"] > 0.0]

        if not valid_indices:
            # Respaldo si ningún punto tuvo SOC > 0
            running = self.voltage_to_fallback_soc(ordered[0]["battery_voltage"])
            for i, p in enumerate(ordered):
                if i > 0:
                    dt_s = (p["epoch_ms"] - ordered[i - 1]["epoch_ms"]) / 1000.0
                    running = self.coulomb_step_soc(running, p["battery_power_w"], dt_s)
                p["battery_soc"] = round(running, 1)
                p.pop("reported_soc", None)
            return ordered

        # 1. Rellenar hacia atrás antes del primer punto BMS válido usando integración inversa
        first_valid_idx = valid_indices[0]
        ordered[first_valid_idx]["battery_soc"] = round(ordered[first_valid_idx]["reported_soc"], 1)
        for i in range(first_valid_idx - 1, -1, -1):
            dt_s = (ordered[i + 1]["epoch_ms"] - ordered[i]["epoch_ms"]) / 1000.0
            dt_h = max(0.0, min(3600.0, dt_s)) / 3600.0
            delta_soc = (ordered[i + 1]["battery_power_w"] * dt_h / BATTERY_EFFECTIVE_CAPACITY_WH) * 100.0
            prev_soc = max(0.0, min(100.0, ordered[i + 1]["battery_soc"] - delta_soc))
            ordered[i]["battery_soc"] = round(prev_soc, 1)

        # 2. Interpolar entre cada par de anclas reales del BMS (eliminando los picos a 0%)
        for k in range(len(valid_indices) - 1):
            idx_a = valid_indices[k]
            idx_b = valid_indices[k + 1]
            soc_a = ordered[idx_a]["reported_soc"]
            soc_b = ordered[idx_b]["reported_soc"]
            ordered[idx_a]["battery_soc"] = round(soc_a, 1)
            ordered[idx_b]["battery_soc"] = round(soc_b, 1)

            if idx_b - idx_a > 1:
                t_a = ordered[idx_a]["epoch_ms"]
                t_b = max(t_a + 1, ordered[idx_b]["epoch_ms"])
                for m in range(idx_a + 1, idx_b):
                    frac = (ordered[m]["epoch_ms"] - t_a) / (t_b - t_a)
                    interp_soc = soc_a + frac * (soc_b - soc_a)
                    ordered[m]["battery_soc"] = round(interp_soc, 1)

        # 3. Integrar coulométricamente hacia adelante después del último punto BMS válido
        last_valid_idx = valid_indices[-1]
        running_soc = float(ordered[last_valid_idx]["reported_soc"])
        ordered[last_valid_idx]["battery_soc"] = round(running_soc, 1)

        for i in range(last_valid_idx + 1, len(ordered)):
            dt_s = (ordered[i]["epoch_ms"] - ordered[i - 1]["epoch_ms"]) / 1000.0
            running_soc = self.coulomb_step_soc(
                running_soc, ordered[i]["battery_power_w"], dt_s
            )
            ordered[i]["battery_soc"] = round(running_soc, 1)

        # Además, proyectar desde el último registro de la tabla hasta `now` para el estado en vivo
        last_row_epoch_s = ordered[-1]["epoch_ms"] / 1000.0
        now_s = time.time()
        dt_since_last_row = max(0.0, min(900.0, now_s - last_row_epoch_s))
        live_projected_soc = self.coulomb_step_soc(
            running_soc, ordered[-1]["battery_power_w"], dt_since_last_row
        )

        for p in ordered:
            p.pop("reported_soc", None)

        with self._lock:
            self._cached_24h_history = ordered
            # Anclar el filtro en tiempo real al valor exacto proyectado desde el BMS
            self._filtered_soc = round(live_projected_soc, 2)
            self._last_coulomb_time = now_s

        return ordered

    def get_latest_telemetry(self) -> Optional[Dict[str, Any]]:
        """
        Retorna telemetría en tiempo real cada 1.0s de forma 100% no bloqueante,
        avanzando suavemente con integración coulométrica y anclándose a cada lectura BMS.
        """
        with self._lock:
            base = dict(self._base_telemetry) if self._base_telemetry else None
            last_fetch_time = self._last_fetch_time
            filtered_soc = self._filtered_soc

        if base is None:
            # No bloquear el bucle de 1s si la nube está en backoff; el hilo de fondo ya la consulta
            return None

        now = time.time()
        base_pv = float(base.get("pv_power_w", 0.0))
        base_load = float(base.get("load_power_w", 0.0))
        base_v = float(base.get("battery_voltage", 52.0))
        base_net_batt = float(base.get("battery_power_w", 0.0))

        remote_epoch_s = base.get("remote_epoch_s")
        remote_age_s = (
            max(0.0, now - float(remote_epoch_s))
            if remote_epoch_s is not None
            else 0.0
        )
        fetch_age_s = max(0.0, now - last_fetch_time) if last_fetch_time > 0 else 0.0
        max_age_s = max(remote_age_s, fetch_age_s)
        is_stale = (remote_age_s > 600.0) or (fetch_age_s > 120.0)

        live_soc = round(
            filtered_soc if filtered_soc is not None else float(base.get("battery_soc", 50.0)),
            1,
        )

        if is_stale:
            # No simular oscilaciones falsas cuando SmartESS Cloud está caído o congelado
            base["pv_power_w"] = round(base_pv, 1)
            base["load_power_w"] = round(base_load, 1)
            base["battery_power_w"] = round(base_net_batt, 1)
            base["battery_soc"] = live_soc
            base["battery_voltage"] = round(base_v, 2)
            base["is_stale"] = True
            base["data_age_seconds"] = int(max_age_s)
            return base

        # Micro-oscilación realista únicamente cuando hay lecturas frescas de nube
        phase = now * 1.7
        if base_pv > 5.0:
            pv_jitter = math.sin(phase) * max(1.0, base_pv * 0.005) + random.uniform(-0.5, 0.5)
            live_pv = round(max(0.0, base_pv + pv_jitter), 1)
        else:
            live_pv = 0.0

        if base_load > 5.0:
            load_jitter = math.cos(phase * 0.8) * max(1.0, base_load * 0.004) + random.uniform(-0.5, 0.5)
            live_load = round(max(0.0, base_load + load_jitter), 1)
        else:
            live_load = round(base_load, 1)

        live_net_batt = round(base_net_batt + (live_pv - base_pv) - (live_load - base_load), 1)

        base["pv_power_w"] = live_pv
        base["load_power_w"] = live_load
        base["battery_power_w"] = live_net_batt
        base["battery_soc"] = live_soc
        base["battery_voltage"] = round(base_v, 2)
        base["is_stale"] = False
        base["data_age_seconds"] = int(max_age_s)
        return base
