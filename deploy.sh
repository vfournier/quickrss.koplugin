#!/bin/bash

# Define your plugin name
PLUGIN_NAME="quickrss.koplugin"

# Define paths
SOURCE_DIR="./${PLUGIN_NAME}"
KOBO_DIR="/Volumes/KOBOeReader/.adds/koreader/plugins/${PLUGIN_NAME}"

# Check if Kobo is mounted
if [[ ! -d "/Volumes/KOBOeReader/.adds/koreader" ]]; then
    echo "Error: Kobo not mounted at /Volumes/KOBOeReader"
    exit 1
fi

TARGET_DIR="$KOBO_DIR"
echo "Deploying to Kobo device..."

# Create the target directory if it doesn't exist
mkdir -p "$TARGET_DIR"

# Sync the files cleanly (removes old files in target if deleted in source)
rsync -av --delete "$SOURCE_DIR/" "$TARGET_DIR/"

echo "Successfully synced ${PLUGIN_NAME} to $TARGET_DIR"
