#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# INSTALADOR AUTOMÁTICO SERVIDOR SOLAR EN LINUX (HP PRINCIPAL 24/7)
# Configura Mosquitto MQTT, entorno Python, servicio systemd (auto-arranque tras
# reinicios o cortes de luz), zona horaria y prevención de suspensión.
# ==============================================================================

if [ "$(uname -s)" != "Linux" ]; then
  echo "❌ Este script es solo para ejecutarse en el computador HP con Linux."
  exit 1
fi

if [ "$(id -u)" -eq 0 ]; then
  echo "❌ Ejecuta este script con tu usuario normal (no como root); pedirá sudo cuando sea necesario."
  exit 1
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND_DIR="$ROOT_DIR/backend"
ENV_FILE="$BACKEND_DIR/.env"
DB_FILE="$BACKEND_DIR/solar_history.db"
RUN_USER="$(id -un)"

echo "🚀 Instalando Servidor Monitor Solar Familiar en $ROOT_DIR (usuario: $RUN_USER)"

# 1. Verificar archivos secretos/locales copiados desde el Mac
if [ ! -f "$ENV_FILE" ]; then
  echo "❌ Falta $ENV_FILE"
  echo "   Copia backend/.env desde tu Mac al HP antes de ejecutar este instalador."
  exit 1
fi

if [ ! -f "$DB_FILE" ]; then
  echo "❌ Falta $DB_FILE"
  echo "   Copia backend/solar_history.db desde tu Mac para conservar historial y acceso EMQX Cloud."
  exit 1
fi

# Verificar si solar_history.db tiene cloud_mqtt_config (EMQX Nube)
HAS_CLOUD_MQTT=$(python3 - <<PY
import sqlite3
try:
    conn = sqlite3.connect("$DB_FILE")
    row = conn.execute("SELECT val FROM db_meta WHERE key = 'cloud_mqtt_config'").fetchone()
    print("OK" if row and row[0] else "NO")
except Exception:
    print("NO")
PY
)
if [ "$HAS_CLOUD_MQTT" != "OK" ]; then
  echo "⚠️  Advertencia: $DB_FILE no contiene 'cloud_mqtt_config' (EMQX Nube)."
  echo "   Asegúrate de haber copiado el archivo solar_history.db actual de tu Mac."
fi

# 2. Instalar dependencias del sistema (Debian/Ubuntu/Mint vs Fedora/Arch)
if command -v apt-get >/dev/null 2>&1; then
  echo "📦 Instalando Mosquitto y Python..."
  sudo apt-get update -qq
  sudo apt-get install -y python3 python3-venv python3-pip mosquitto mosquitto-clients
elif command -v dnf >/dev/null 2>&1; then
  sudo dnf install -y python3 python3-pip mosquitto
elif command -v pacman >/dev/null 2>&1; then
  sudo pacman -Sy --noconfirm python python-pip mosquitto
else
  echo "⚠️  Gestor de paquetes no reconocido: asegúrate de tener python3, venv y mosquitto instalados."
fi

# 3. Configurar Mosquitto escuchando en toda la red local (puerto 1883)
echo "🔧 Configurando broker Mosquitto en 0.0.0.0:1883..."
sudo mkdir -p /etc/mosquitto/conf.d /var/lib/mosquitto /var/log/mosquitto
if [ ! -f /etc/mosquitto/mosquitto.conf ]; then
  sudo tee /etc/mosquitto/mosquitto.conf >/dev/null <<'EOF'
persistence true
persistence_location /var/lib/mosquitto/
log_dest syslog
include_dir /etc/mosquitto/conf.d
EOF
elif ! grep -q "conf.d" /etc/mosquitto/mosquitto.conf; then
  echo "include_dir /etc/mosquitto/conf.d" | sudo tee -a /etc/mosquitto/mosquitto.conf >/dev/null
fi

sudo cp "$BACKEND_DIR/mosquitto/mosquitto_linux.conf" /etc/mosquitto/conf.d/solar_monitor.conf
sudo chmod 755 /etc/mosquitto /etc/mosquitto/conf.d
sudo chmod 644 /etc/mosquitto/mosquitto.conf /etc/mosquitto/conf.d/solar_monitor.conf
sudo chown -R mosquitto:mosquitto /var/lib/mosquitto /var/log/mosquitto
if command -v restorecon >/dev/null 2>&1; then
  sudo restorecon -Rv /etc/mosquitto /var/lib/mosquitto /var/log/mosquitto >/dev/null 2>&1 || true
fi

sudo systemctl reset-failed mosquitto 2>/dev/null || true
sudo systemctl enable --now mosquitto
sudo systemctl restart mosquitto

# Abrir puerto 1883/tcp en firewalld (Fedora) o UFW (Ubuntu/Debian)
if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
  echo "🛡️  Abriendo puerto 1883/tcp en firewalld (Fedora)..."
  sudo firewall-cmd --permanent --add-port=1883/tcp >/dev/null
  sudo firewall-cmd --reload >/dev/null
elif command -v ufw >/dev/null 2>&1; then
  if sudo ufw status | grep -qi "Status: active"; then
    echo "🛡️  Abriendo puerto 1883/tcp en UFW para los celulares de la casa..."
    sudo ufw allow 1883/tcp >/dev/null
  fi
fi

# 4. Crear entorno virtual Python e instalar librerías
echo "🐍 Configurando entorno Python en $BACKEND_DIR/venv..."
if [ ! -d "$BACKEND_DIR/venv" ]; then
  python3 -m venv "$BACKEND_DIR/venv"
fi
"$BACKEND_DIR/venv/bin/pip" install --upgrade pip -q
"$BACKEND_DIR/venv/bin/pip" install -r "$BACKEND_DIR/requirements.txt" -q
if command -v chcon >/dev/null 2>&1; then
  sudo chcon -R -t bin_t "$BACKEND_DIR/venv/bin" 2>/dev/null || true
fi

# No reutilizar caché de token viejo de otro equipo al migrar
rm -f "$BACKEND_DIR/logs/.smartess_token.json"
mkdir -p "$BACKEND_DIR/logs"

# 5. Zona horaria Colombia y anti-suspensión (tapa cerrada / inactividad / Wi-Fi)
echo "🕒 Ajustando zona horaria America/Bogota y prevención de reposo..."
sudo timedatectl set-timezone America/Bogota || true

sudo mkdir -p /etc/systemd/logind.conf.d
sudo tee /etc/systemd/logind.conf.d/99-solar-no-sleep.conf >/dev/null <<'EOF'
[Login]
HandleLidSwitch=ignore
HandleLidSwitchExternalPower=ignore
IdleAction=ignore
EOF
sudo systemctl kill -s HUP systemd-logind 2>/dev/null || true

if [ -d /etc/NetworkManager/conf.d ]; then
  sudo tee /etc/NetworkManager/conf.d/99-solar-wifi-powersave-off.conf >/dev/null <<'EOF'
[connection]
wifi.powersave = 2
EOF
  sudo systemctl reload NetworkManager 2>/dev/null || true
fi

# 6. Registrar servicio systemd solar-monitor.service para arranque 24/7
echo "⚙️  Registrando servicio systemd solar-monitor.service..."
sudo tee /etc/systemd/system/solar-monitor.service >/dev/null <<EOF
[Unit]
Description=Monitor Solar Familiar Backend (SmartESS + MQTT + Alertas)
After=network-online.target mosquitto.service
Wants=network-online.target

[Service]
Type=simple
User=$RUN_USER
WorkingDirectory=$BACKEND_DIR
ExecStart=$BACKEND_DIR/venv/bin/python3 $BACKEND_DIR/solar_monitor.py
Restart=always
RestartSec=10
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable solar-monitor.service
sudo systemctl restart solar-monitor.service

sleep 4

LAN_IPS="$(hostname -I 2>/dev/null | xargs || echo 'desconocida')"
echo ""
echo "=================================================================="
echo "✅ SERVIDOR SOLAR HP LINUX INSTALADO Y ACTIVO"
echo "=================================================================="
echo "• Estado Mosquitto:    $(systemctl is-active mosquitto || true)"
echo "• Estado Monitor Solar:$(systemctl is-active solar-monitor || true)"
echo "• IP local del HP:     $LAN_IPS"
echo ""
echo "📲 Siguientes pasos:"
echo "  1. En tu Mac ejecuta: ./detener_servidor.sh  (¡muy importante no dejar ambos activos!)"
echo "  2. En el celular de tu suegro (Configuración -> Broker Local),"
echo "     cambia la IP del broker a la IP del HP: $(echo "$LAN_IPS" | awk '{print $1}')"
echo "  3. Ver logs en vivo en el HP: tail -f $BACKEND_DIR/logs/solar_monitor.log"
echo "=================================================================="
