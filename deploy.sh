#!/bin/bash
set -euo pipefail

PLUGIN_NAME="quickrss.koplugin"
SOURCE_DIR="./${PLUGIN_NAME}"
KOBO_DIR="/Volumes/KOBOeReader/.adds/koreader/plugins/${PLUGIN_NAME}"
LINUX_DIR="$HOME/.config/koreader/plugins/${PLUGIN_NAME}"

if [[ -d "/Volumes/KOBOeReader/.adds/koreader" ]]; then
    TARGET_DIR="$KOBO_DIR"
    echo "Deploying ${PLUGIN_NAME} to Kobo at ${TARGET_DIR}..."
elif [[ -d "$HOME/.config/koreader" ]]; then
    TARGET_DIR="$LINUX_DIR"
    echo "Deploying ${PLUGIN_NAME} to local KOReader at ${TARGET_DIR}..."
else
    echo "Error: Neither Kobo (/Volumes/KOBOeReader/.adds/koreader) nor local KOReader ($HOME/.config/koreader) found."
    exit 1
fi

mkdir -p "$TARGET_DIR"
rsync -av --delete "$SOURCE_DIR/" "$TARGET_DIR/"
echo "Successfully synced ${PLUGIN_NAME} to ${TARGET_DIR}"
