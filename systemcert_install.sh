#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Android System CA Certificate Installer
# Usage: ./systemcert_install.sh --file=/path/to/cacert.der
# ============================================================

readonly SCRIPT_NAME="$(basename "$0")"
readonly REMOTE_DIR="/data/local/tmp/systemcert"
readonly BACKUP_DIR="${REMOTE_DIR}/backup"

TARGET="/system/etc/security/cacerts"
CERT_FILE=""

# ------------------------- Helpers ---------------------------

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[-]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage:
  ${SCRIPT_NAME} --file=/path/to/cacert.der

Options:
  --file=PATH    DER certificate file
  --help         Show this help

EOF
    exit 0
}

# ------------------------- Arguments -------------------------

for arg in "$@"; do
    case "$arg" in
        --file=*)
            CERT_FILE="${arg#*=}"
            ;;
        --help|-h)
            usage
            ;;
        *)
            die "Unknown argument: $arg"
            ;;
    esac
done

[[ -n "$CERT_FILE" ]] || die "Missing --file argument"
[[ -f "$CERT_FILE" ]] || die "Certificate not found: $CERT_FILE"

command -v adb >/dev/null || die "ADB is not installed"
command -v openssl >/dev/null || die "OpenSSL is not installed"

# --------------------- Certificate Prep ----------------------

log "Converting DER certificate to PEM..."

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

openssl x509 \
    -inform DER \
    -in "$CERT_FILE" \
    -out "$TMP_DIR/burp.pem" \
    || die "Invalid DER certificate"

HASH="$(openssl x509 \
    -in "$TMP_DIR/burp.pem" \
    -subject_hash_old \
    -noout)"

CERT_NAME="${HASH}.0"

cp "$TMP_DIR/burp.pem" "$TMP_DIR/$CERT_NAME"

log "Certificate hash: $HASH"

# ------------------------- ADB Setup -------------------------

adb get-state >/dev/null 2>&1 || die "No connected ADB device"

log "Checking root access..."

adb root >/dev/null 2>&1 || true

adb wait-for-device

ROOT_ID="$(adb shell su -c id 2>/dev/null | tr -d '\r')"

[[ "$ROOT_ID" == *"uid=0"* ]] || die "Root access unavailable"

log "Root access confirmed"

# --------------------- Device Detection ----------------------

log "Detecting Android CA directory..."

if adb shell su -c \
    'test -d /apex/com.android.conscrypt/cacerts' >/dev/null 2>&1; then
    TARGET="/apex/com.android.conscrypt/cacerts"
elif adb shell su -c \
    'test -d /system/etc/security/cacerts' >/dev/null 2>&1; then
    TARGET="/system/etc/security/cacerts"
else
    die "No recognized CA directory found"
fi

log "Target directory: $TARGET"

# --------------------- Transfer Files ------------------------

log "Preparing remote directories..."

adb shell su -c "mkdir -p '$BACKUP_DIR'"

adb push "$TMP_DIR/$CERT_NAME" \
    "${REMOTE_DIR}/${CERT_NAME}" >/dev/null

# --------------------- Backup Certificates ------------------

log "Backing up existing system certificates..."

adb shell su -c "
    cp -a '$TARGET/.' '$BACKUP_DIR/' &&
    test -n \"\$(ls -A '$BACKUP_DIR')\"
" || die "Certificate backup failed"

# --------------------- Mount tmpfs ---------------------------

log "Mounting tmpfs overlay..."

adb shell su -c "
    mount -t tmpfs -o mode=755 tmpfs '$TARGET'
" || die "tmpfs mount failed"

# --------------------- Restore Certificates ------------------

log "Restoring original certificates..."

adb shell su -c "
    cp -a '$BACKUP_DIR/.' '$TARGET/'
" || die "Failed to restore original certificates"

# --------------------- Install Burp CA -----------------------

log "Installing Burp CA certificate..."

adb shell su -c "
    cp '${REMOTE_DIR}/${CERT_NAME}' '$TARGET/${CERT_NAME}' &&
    chown root:root '$TARGET/${CERT_NAME}' &&
    chmod 644 '$TARGET/${CERT_NAME}' &&
    chcon u:object_r:system_file:s0 '$TARGET/${CERT_NAME}'
" || die "Certificate installation failed"

# --------------------- Normalize Permissions -----------------

log "Applying certificate permissions..."

adb shell su -c "
    chown root:root '$TARGET'/* &&
    chmod 644 '$TARGET'/* &&
    chcon u:object_r:system_file:s0 '$TARGET'/*
" || die "Permission configuration failed"

# --------------------- Verification --------------------------

log "Verifying installation..."

adb shell su -c "
    test -f '$TARGET/${CERT_NAME}' &&
    ls -lZ '$TARGET/${CERT_NAME}'
" || die "Certificate verification failed"

log "Burp CA successfully installed!"
log "Certificate: ${CERT_NAME}"
log "Location: ${TARGET}"
log "No reboot required for the temporary overlay."
