#!/usr/bin/env bash

set -Eeuo pipefail

# ============================================================
# Android System CA Certificate Installer
# Usage: ./systemcert_install.sh [--proxy=http://ip:port]
# ============================================================

readonly SCRIPT_NAME="$(basename "$0")"
readonly REMOTE_DIR="/data/local/tmp/systemcert"
readonly SYSTEM_CACERTS="/system/etc/security/cacerts"
readonly APEX_CACERTS="/apex/com.android.conscrypt/cacerts"
readonly DEFAULT_PROXY="http://127.0.0.1:8080"

PROXY_URL="$DEFAULT_PROXY"
CERT_FILE=""
ROOT_MODE=""

# ------------------------- Helpers ---------------------------

log()  { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[-]\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage:
  ${SCRIPT_NAME} [--proxy=http://ip:port]

Options:
  --proxy=URL    Proxy URL to fetch the CA certificate from
                 (default: ${DEFAULT_PROXY})
  --help         Show this help

The script automatically fetches cacert.der from the proxy. By default it
uses http://burp/cert through the proxy and falls back to /cacert.der or
/cert directly on the proxy URL.

EOF
    exit 0
}

# ------------------------- Arguments -------------------------

for arg in "$@"; do
    case "$arg" in
        --proxy=*)
            PROXY_URL="${arg#*=}"
            ;;
        --help|-h)
            usage
            ;;
        *)
            die "Unknown argument: $arg"
            ;;
    esac
done

[[ -n "$PROXY_URL" ]] || die "Missing --proxy argument"
if [[ "$PROXY_URL" != http://* && "$PROXY_URL" != https://* ]]; then
    PROXY_URL="http://${PROXY_URL}"
fi
PROXY_URL="${PROXY_URL%/}"

command -v adb >/dev/null || die "ADB is not installed"
command -v openssl >/dev/null || die "OpenSSL is not installed"
command -v curl >/dev/null || die "curl is not installed"

# --------------------- Fetch Certificate ---------------------

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

CERT_FILE="$TMP_DIR/cacert.der"
FETCH_CANDIDATE="$TMP_DIR/candidate.der"

cert_is_valid() {
    local file="$1"
    openssl x509 -in "$file" -inform DER -noout >/dev/null 2>&1 ||
        openssl x509 -in "$file" -inform PEM -noout >/dev/null 2>&1
}

try_fetch() {
    local url="$1"
    local proxy="${2:-}"
    local curl_args=(--silent --show-error --fail --location
        --connect-timeout 5 --max-time 15 --output "$FETCH_CANDIDATE")

    rm -f "$FETCH_CANDIDATE"
    if [[ -n "$proxy" ]]; then
        curl_args+=(--proxy "$proxy" --noproxy "")
    fi

    if curl "${curl_args[@]}" "$url" >/dev/null 2>&1 &&
        [[ -s "$FETCH_CANDIDATE" ]] &&
        cert_is_valid "$FETCH_CANDIDATE"; then
        cp "$FETCH_CANDIDATE" "$CERT_FILE"
        return 0
    fi
    return 1
}

log "Fetching CA certificate from proxy: ${PROXY_URL}..."

if try_fetch "http://burp/cert" "$PROXY_URL"; then
    :
elif try_fetch "${PROXY_URL}/cacert.der"; then
    :
elif try_fetch "${PROXY_URL}/cert"; then
    :
else
    die "Failed to fetch a valid CA certificate from ${PROXY_URL}"
fi

log "CA certificate fetched"

# --------------------- Certificate Prep ----------------------

log "Converting certificate to PEM..."

if ! openssl x509 -inform DER -in "$CERT_FILE" \
    -out "$TMP_DIR/cert.pem" 2>/dev/null; then
    if ! openssl x509 -inform PEM -in "$CERT_FILE" \
        -out "$TMP_DIR/cert.pem" 2>/dev/null; then
        die "Invalid certificate fetched from proxy: $PROXY_URL"
    fi
fi

HASH="$(openssl x509 \
    -in "$TMP_DIR/cert.pem" \
    -subject_hash_old \
    -noout)"

CERT_NAME="${HASH}.0"

cp "$TMP_DIR/cert.pem" "$TMP_DIR/$CERT_NAME"
openssl x509 -in "$TMP_DIR/cert.pem" -outform DER \
    -out "$TMP_DIR/$CERT_NAME.der"

log "Certificate hash: $HASH"

# ------------------------- ADB Setup -------------------------

adb get-state >/dev/null 2>&1 || die "No connected ADB device"

log "Checking root access..."

device_is_root() {
    adb shell id 2>/dev/null | tr -d '\r' | grep -q 'uid=0'
}

setup_root() {
    # Some emulators / userdebug builds can run adbd as root directly.
    if device_is_root; then
        ROOT_MODE="direct"
        return 0
    fi

    adb root >/dev/null 2>&1 || true
    adb wait-for-device

    if device_is_root; then
        ROOT_MODE="direct"
        return 0
    fi

    # Magisk / SuperSU style su: su -c 'command'
    if adb shell 'su -c id' 2>/dev/null \
        | tr -d '\r' | grep -q 'uid=0'; then
        ROOT_MODE="su_c"
        return 0
    fi

    # AOSP toybox su: su [USER [COMMAND...]]
    if adb shell 'su 0 id' 2>/dev/null \
        | tr -d '\r' | grep -q 'uid=0'; then
        ROOT_MODE="su_0"
        return 0
    fi

    return 1
}

setup_root || die "Root access unavailable (tried adb root, su -c, and su 0)"

log "Root access confirmed"

shell_quote() {
    local s="$1"
    s="${s//\'/\'\\\'\'}"
    printf "'%s'" "$s"
}

run_root() {
    local cmd="$1" quoted
    quoted="$(shell_quote "$cmd")"

    case "$ROOT_MODE" in
        direct) adb shell "$cmd" ;;
        su_c)   adb shell "su -c $quoted" ;;
        su_0)   adb shell "su 0 sh -c $quoted" ;;
        *)      die "Internal error: unknown root mode '$ROOT_MODE'" ;;
    esac
}

# --------------------- Device Detection ----------------------

log "Detecting Android CA directory..."

if run_root "test -d '$APEX_CACERTS'"; then
    TARGET="$APEX_CACERTS"
else
    TARGET="$SYSTEM_CACERTS"
fi

log "Target directory: $TARGET"

# --------------------- Transfer Files ------------------------

log "Preparing remote directories..."

run_root "rm -rf '$REMOTE_DIR'" || die "Failed to clean remote directory"
adb shell mkdir -p "$REMOTE_DIR" || die "Failed to create remote directory"
adb push "$TMP_DIR/$CERT_NAME" "${REMOTE_DIR}/${CERT_NAME}" >/dev/null \
    || die "Failed to push certificate"
adb push "$TMP_DIR/$CERT_NAME.der" "${REMOTE_DIR}/${CERT_NAME}.der" >/dev/null \
    || die "Failed to push DER certificate"

DEVICE_SCRIPT="$TMP_DIR/install_on_device.sh"

cat > "$DEVICE_SCRIPT" <<'DEVICE_SCRIPT_EOF'
#!/system/bin/sh
set -eu

CERT_NAME="$1"
REMOTE_DIR="/data/local/tmp/systemcert"
CERT_FILE="$REMOTE_DIR/$CERT_NAME"
USER_CERT_FILE="$REMOTE_DIR/$CERT_NAME.der"
SYSTEM_CACERTS="/system/etc/security/cacerts"
APEX_CACERTS="/apex/com.android.conscrypt/cacerts"
BACKUP_DIR="$REMOTE_DIR/backup"

[ -f "$CERT_FILE" ] || {
    echo "Certificate file not found: $CERT_FILE" >&2
    exit 1
}
[ -f "$USER_CERT_FILE" ] || {
    echo "DER certificate file not found: $USER_CERT_FILE" >&2
    exit 1
}
[ -d "$SYSTEM_CACERTS" ] || {
    echo "System CA directory not found: $SYSTEM_CACERTS" >&2
    exit 1
}

HAS_APEX=0
if [ -d "$APEX_CACERTS" ]; then
    SOURCE_DIR="$APEX_CACERTS"
    HAS_APEX=1
else
    SOURCE_DIR="$SYSTEM_CACERTS"
fi

mount_fs_type() {
    awk -v p="$1" '$5 == p {
        for (i = 1; i <= NF; i++) {
            if ($i == "-") {
                print $(i + 1)
                exit
            }
        }
    }' /proc/self/mountinfo 2>/dev/null
}

# Reuse an existing writable overlay instead of stacking a new tmpfs mount
# on every run. Mounts can propagate through shared mount namespaces, so
# remounting repeatedly would leave many layers behind.
OVERLAY_ACTIVE=0
if [ "$(mount_fs_type "$SYSTEM_CACERTS")" = "tmpfs" ]; then
    OVERLAY_ACTIVE=1
fi

if [ "$OVERLAY_ACTIVE" -eq 0 ]; then
    # Back up the certificates currently in use (outside the directory that
    # will be hidden by the tmpfs mount).
    echo "Backing up certificates from $SOURCE_DIR..."
    rm -rf "$BACKUP_DIR"
    mkdir -p "$BACKUP_DIR"
    chmod 700 "$BACKUP_DIR"
    cp -a "$SOURCE_DIR"/. "$BACKUP_DIR"/

    if [ -z "$(ls -A "$BACKUP_DIR")" ]; then
        echo "Certificate backup failed (backup directory is empty)" >&2
        exit 1
    fi

    # Mount a writable in-memory filesystem over the system cert directory.
    echo "Mounting writable certificate store..."
    mount -t tmpfs -o mode=755 tmpfs "$SYSTEM_CACERTS"

    echo "Restoring certificates and installing $CERT_NAME..."
    cp -a "$BACKUP_DIR"/. "$SYSTEM_CACERTS"/
else
    echo "Reusing existing writable certificate store overlay..."
    echo "Installing $CERT_NAME..."
fi

cp "$CERT_FILE" "$SYSTEM_CACERTS/$CERT_NAME"

# Match the ownership, permissions, and SELinux label of system certs.
chown root:root "$SYSTEM_CACERTS" "$SYSTEM_CACERTS"/*
chmod 755 "$SYSTEM_CACERTS"
chmod 644 "$SYSTEM_CACERTS"/*
if ! chcon u:object_r:system_security_cacerts_file:s0 \
    "$SYSTEM_CACERTS" "$SYSTEM_CACERTS"/* 2>/dev/null; then
    chcon u:object_r:system_file:s0 "$SYSTEM_CACERTS" "$SYSTEM_CACERTS"/*
fi

# Android 14+ reads system CAs from the Conscrypt APEX, which lives in
# per-process mount namespaces. Bind our updated cert store over it in
# every existing process mount namespace (including Zygote, so newly
# launched apps inherit it). Skip namespaces that are already injected.
if [ "$HAS_APEX" -eq 1 ]; then
    echo "Injecting certificate store into mount namespaces..."
    command -v nsenter >/dev/null 2>&1 || {
        echo "nsenter is required to install into the Conscrypt APEX" >&2
        exit 1
    }

    SEEN_NS=" "
    INJECTED=0

    inject_pid() {
        pid="$1"
        ns="$(readlink "/proc/$pid/ns/mnt" 2>/dev/null || true)"
        [ -n "$ns" ] || return 0

        case "$SEEN_NS" in
            *" $ns "*) return 0 ;;
        esac
        SEEN_NS="$SEEN_NS$ns "

        # The bind mount is already active when both paths resolve to the
        # same filesystem (our tmpfs overlay).
        if nsenter --mount="/proc/$pid/ns/mnt" -- sh -c \
            '[ "$(stat -c %d /system/etc/security/cacerts 2>/dev/null)" = "$(stat -c %d /apex/com.android.conscrypt/cacerts 2>/dev/null)" ]' \
            2>/dev/null; then
            return 0
        fi

        if nsenter --mount="/proc/$pid/ns/mnt" -- \
            test -d "$APEX_CACERTS" 2>/dev/null; then
            if nsenter --mount="/proc/$pid/ns/mnt" -- \
                mount --bind "$SYSTEM_CACERTS" "$APEX_CACERTS" 2>/dev/null; then
                INJECTED=$((INJECTED + 1))
            else
                echo "Warning: could not inject mount namespace of PID $pid" >&2
            fi
        fi
    }

    inject_pid "$$"
    for proc_dir in /proc/[0-9]*; do
        inject_pid "${proc_dir#/proc/}"
    done

    echo "Injected into $INJECTED process mount namespace(s)"
fi

# Verify the new certificate is present in the active CA store.
[ -f "$SYSTEM_CACERTS/$CERT_NAME" ] || {
    echo "Certificate missing from $SYSTEM_CACERTS" >&2
    exit 1
}

if [ "$HAS_APEX" -eq 1 ]; then
    [ -f "$APEX_CACERTS/$CERT_NAME" ] || {
        echo "Certificate missing from $APEX_CACERTS" >&2
        exit 1
    }

    for zygote_name in zygote zygote64; do
        for zygote_pid in $(pidof "$zygote_name" 2>/dev/null || true); do
            nsenter --mount="/proc/$zygote_pid/ns/mnt" -- \
                test -f "$APEX_CACERTS/$CERT_NAME" || {
                echo "Certificate not visible in $zygote_name (PID $zygote_pid)" >&2
                exit 1
            }
        done
    done
fi

# Install the certificate into Android's user CA store for every profile.
install_user_ca() {
    user_dir="$1"
    user_ca_dir="$user_dir/cacerts-added"
    user_ca_file="$user_ca_dir/$CERT_NAME"

    mkdir -p "$user_ca_dir" || return 1
    cp "$USER_CERT_FILE" "$user_ca_file" || return 1
    chown system:system "$user_ca_dir" "$user_ca_file" || return 1
    chmod 755 "$user_ca_dir"
    chmod 644 "$user_ca_file"

    if ! { command -v restorecon >/dev/null 2>&1 &&
        restorecon "$user_ca_dir" "$user_ca_file" >/dev/null 2>&1; }; then
        chcon u:object_r:misc_user_data_file:s0 \
            "$user_ca_dir" "$user_ca_file" 2>/dev/null || true
    fi

    [ -f "$user_ca_file" ]
}

echo "Installing certificate into user CA store..."
USER_INSTALLED=0

for user_dir in /data/misc/user/[0-9]*; do
    [ -d "$user_dir" ] || continue
    if install_user_ca "$user_dir"; then
        USER_INSTALLED=$((USER_INSTALLED + 1))
    else
        echo "Warning: failed to install user CA in $user_dir" >&2
    fi
done

if [ "$USER_INSTALLED" -eq 0 ]; then
    CURRENT_USER="$(am get-current-user 2>/dev/null | tr -d '\r' || true)"
    case "$CURRENT_USER" in
        ''|*[!0-9]*) CURRENT_USER=0 ;;
    esac
    install_user_ca "/data/misc/user/$CURRENT_USER" || {
        echo "Failed to install user CA certificate" >&2
        exit 1
    }
    USER_INSTALLED=1
fi

echo "Installed user CA certificate for $USER_INSTALLED user profile(s)"
echo "Device-side certificate installation complete."
DEVICE_SCRIPT_EOF

adb push "$DEVICE_SCRIPT" "${REMOTE_DIR}/install.sh" >/dev/null \
    || die "Failed to push installation script"

# --------------------- Install On Device ---------------------

log "Installing system CA certificate..."
run_root "sh '${REMOTE_DIR}/install.sh' '${CERT_NAME}'" \
    || die "Certificate installation failed"

# --------------------- Verification --------------------------

log "Verifying installation..."

run_root "test -f '${TARGET}/${CERT_NAME}' && ls -lZ '${TARGET}/${CERT_NAME}'" \
    || die "Certificate verification failed"

log "System and user CA certificates successfully installed!"
log "Certificate: ${CERT_NAME}"
log "System location: ${TARGET}"
log "User location: /data/misc/user/<id>/cacerts-added/${CERT_NAME}"
log "The user CA certificate persists across reboots."
warn "The tmpfs system overlay is temporary and will be lost after a reboot."
