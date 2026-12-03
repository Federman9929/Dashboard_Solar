#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$ROOT_DIR/solar_family_app"
PUBSPEC="$APP_DIR/pubspec.yaml"
MANIFEST="$ROOT_DIR/app_update.json"
APK_OUT="$ROOT_DIR/Monitor_Solar_Familiar.apk"

NOTES="${1:-Mejoras y correcciones generales en Monitor Solar Familiar.}"

export PATH="/Users/federico/flutter/bin:$PATH"

CURRENT_LINE=$(grep -E '^version:[[:space:]]*' "$PUBSPEC" | head -n 1)
CURRENT_VER=$(echo "$CURRENT_LINE" | awk '{print $2}')
VER_NAME="${CURRENT_VER%%+*}"
BUILD_NUM="${CURRENT_VER##*+}"

IFS='.' read -r MAJOR MINOR PATCH <<< "$VER_NAME"
NEW_PATCH=$((PATCH + 1))
NEW_BUILD=$((BUILD_NUM + 1))
NEW_NAME="${MAJOR}.${MINOR}.${NEW_PATCH}"
NEW_FULL="${NEW_NAME}+${NEW_BUILD}"
TODAY=$(date +%Y-%m-%d)

echo "🔄 Subiendo versión: $CURRENT_VER -> $NEW_FULL"

python3 - <<PY
from pathlib import Path
import json

pubspec = Path("$PUBSPEC")
text = pubspec.read_text()
text = text.replace("version: $CURRENT_VER", "version: $NEW_FULL", 1)
pubspec.write_text(text)

manifest = Path("$MANIFEST")
data = {
    "version_code": int("$NEW_BUILD"),
    "version_name": "$NEW_NAME",
    "apk_url": "https://raw.githubusercontent.com/Federman9929/Dashboard_Solar/main/Monitor_Solar_Familiar.apk",
    "release_notes": """$NOTES""",
    "updated_at": "$TODAY",
}
manifest.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n")
PY

echo "🧪 Ejecutando pruebas..."
cd "$APP_DIR"
flutter analyze --no-fatal-infos
flutter test

echo "📦 Compilando APK de lanzamiento..."
flutter build apk --release
cp "$APP_DIR/build/app/outputs/flutter-apk/app-release.apk" "$APK_OUT"

echo "☁️ Publicando actualización automática en GitHub..."
cd "$ROOT_DIR"
git add "$PUBSPEC" "$MANIFEST" "$APK_OUT"
git commit -m "Release v$NEW_FULL: $NOTES"
git push origin main

echo "✅ ¡Listo! Monitor Solar v$NEW_FULL ya está disponible automáticamente para toda la familia."
