# Migración del Servidor Solar al HP Linux (24/7 para viaje)

Esta guía resume el paso completo del servidor desde la MacBook hacia tu computador **HP con Linux** para dejar monitoreo continuo tanto local (celular de tu suegro en casa) como remoto (tu celular y Mac durante el viaje).

---

## Paso 1: Descargar el proyecto en el HP Linux

En una terminal del HP Linux:

```bash
git clone https://github.com/Federman9929/Dashboard_Solar.git
cd Dashboard_Solar
```

*(Si ya lo habías clonado antes, ejecuta `git pull origin main`.)*

---

## Paso 2: Copiar desde la Mac los 2 archivos que NO están en GitHub

Estos dos archivos tienen tus credenciales de SmartESS, la configuración TLS de EMQX Cloud y todo el historial acumulado. Desde la **MacBook**, cópialos por red (`scp`) o con una memoria USB al mismo directorio en el HP:

```bash
cd /Users/federico/Documents/Federico2026/Panel_Solar
scp backend/.env backend/solar_history.db USUARIO_HP@IP_DEL_HP:~/Dashboard_Solar/backend/
```

*(Reemplaza `USUARIO_HP` e `IP_DEL_HP` por el usuario y la IP del HP en tu Wi-Fi).*

---

## Paso 3: Detener el servidor en la MacBook (antes de encender el HP)

> **Importante:** No dejes ambos computadores ejecutando `solar_monitor.py` al mismo tiempo con la misma cuenta de SmartESS (`Federman9915@gmail.com`), porque se desconectan entre sí y duplican tráfico en EMQX Cloud.

En la **MacBook**:

```bash
cd /Users/federico/Documents/Federico2026/Panel_Solar
./detener_servidor.sh
```

Si Homebrew instaló Mosquitto como servicio automático en la Mac, detén también el servicio en la Mac para evitar que arranque solo mientras estás en casa:

```bash
brew services stop mosquitto 2>/dev/null || true
```

---

## Paso 4: Instalar y dejar arrancado en el HP Linux

En el **HP Linux**, dentro de la carpeta `Dashboard_Solar`:

```bash
chmod +x instalar_servidor_linux.sh
./instalar_servidor_linux.sh
```

El instalador deja configurado automáticamente:
- **Mosquitto MQTT** escuchando en `0.0.0.0:1883` (+ regla en `ufw` si está activo).
- Entorno virtual `backend/venv` con `paho-mqtt`, `requests`, `python-dotenv`, `certifi`, `pymodbus`, `pyserial`.
- Servicio **`systemd`** (`solar-monitor.service`) que se inicia solo al encender el HP y se reinicia solo tras caídas o cortes de luz.
- Hora `America/Bogota`, tapa cerrada sin suspender y ahorro de energía Wi-Fi desactivado *(también desactiva la suspensión por inactividad en Ajustes → Energía del escritorio Linux)*.

---

## Paso 5: Verificación de prueba (Mañana martes y miércoles)

1. **Ver logs del HP**: confirma que autenticó en SmartESS y conectó a EMQX Cloud:
   ```bash
   tail -f ~/Dashboard_Solar/backend/logs/solar_monitor.log
   ```
2. **En el celular de tu suegro**:
   - Abre la app y verifica que esté en **`v1.1.2+4`** (en *Configuración → Versión instalada*).
   - En *Configuración → Broker Local*, pon la **IP del HP Linux** (el instalador la imprime al final, por ejemplo `192.168.0.xxx`; idealmente resérvale esa IP en el router para que no cambie).
   - Apaga el Wi-Fi del celular 10 segundos y comprueba que pase a **Nube EMQX** en verde (esto garantiza que **tú desde tu viaje** también verás los datos).
   - Prueba **Permitir 2.º plano (`Sin ahorro ✓`)** y **Probar en 5s** bloqueando la pantalla.
3. **Prueba de reinicio del HP**: reinicia el HP Linux una vez sin tocar nada después; en ~20 segundos ambos celulares deben volver a estar en línea automáticamente.

---

## Comandos útiles en el HP Linux

```bash
# Ver estado del servicio
sudo systemctl status solar-monitor

# Reiniciar servicio si fuera necesario
sudo systemctl restart solar-monitor

# Detener servicio
sudo systemctl stop solar-monitor

# Ver logs en tiempo real
journalctl -u solar-monitor -f
```
