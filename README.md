## Description

`systemcert_install.sh` fetches a CA certificate from a proxy and installs it into Android's system and user certificate stores over ADB.

Android apps do not trust user installed CAs by default. Installing the certificate in the system store makes apps trust it, and the user store copy also supports browsers and apps that read user credentials.

## What problem it solves

The system certificate store is read only, and Android 14 and newer puts the active store in the Conscrypt APEX with per-process mount namespaces. The script uses a temporary `tmpfs` overlay and bind mounts the updated store into process mount namespaces. It also installs the certificate in the user certificate store.

## How it is done

1. Fetch `cacert.der` from the proxy. The default is `http://127.0.0.1:8080`, or pass `--proxy=http://ip:port`.
2. Convert the certificate to PEM and calculate its Android compatible hash.
3. Back up existing certificates and mount `tmpfs` over `/system/etc/security/cacerts`.
4. Restore the original certificates and add the new CA.
5. Fix ownership, permissions, and SELinux labels.
6. On Android 14 and newer, bind mount the updated store over `/apex/com.android.conscrypt/cacerts` in process mount namespaces and Zygote.
7. Install the certificate in `/data/misc/user/<id>/cacerts-added` for the user certificate store.
8. Verify the certificate in both stores.

## Requirements

- `adb` with a connected device
- A running proxy that serves its CA certificate, for example Burp Suite on `127.0.0.1:8080`
- `curl` and `openssl` on the host
- Root access through `adb root`, Magisk or SuperSU `su -c`, or AOSP `su 0`
- `nsenter` on Android 14 and newer

## Usage

Fetch the CA from the default proxy:

```bash
./systemcert_install.sh
```

Use another proxy:

```bash
./systemcert_install.sh --proxy=http://192.168.1.50:8080
```

The certificate is fetched automatically. DER and PEM certificates are accepted.

## Output

```text
[+] Fetching CA certificate from proxy: http://127.0.0.1:8080...
[+] CA certificate fetched
[+] Certificate hash: 9a5ba575
[+] Target directory: /apex/com.android.conscrypt/cacerts
[+] System and user CA certificates successfully installed!
[+] Certificate: 9a5ba575.0
```

![Script output and Android Trusted credentials showing PortSwigger CA](.assets/image.png)

## Notes

- The system installation uses temporary mounts and is lost after a reboot.
- The user CA certificate is stored in `/data` and survives reboots.
- Android 14 and newer uses `/apex/com.android.conscrypt/cacerts`. Older versions use `/system/etc/security/cacerts`.
- Restart running apps after installation so they reload the trust store.
