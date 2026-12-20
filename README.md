## Description

`systemcert_install.sh` fetches a CA certificate, such as the Burp Suite CA, from a local or remote proxy and installs it into the Android system certificate store over ADB.

Android apps do not trust user installed CA certificates by default. If you want to intercept HTTPS traffic from apps that only trust system CAs, the custom CA must be added to the system certificate store with root access.

## What problem it solves

On modern Android versions the system certificate store is read only. Simply copying a certificate into `/system/etc/security/cacerts` fails or has no effect. Android 14 and newer also move the active CA store into the Conscrypt APEX at `/apex/com.android.conscrypt/cacerts`, and each process can have its own mount namespace.

This script works around both problems with a temporary `tmpfs` mount and, on Android 14 and newer, bind mounts into the relevant process mount namespaces. The certificate stays active until the device reboots.

## How it is done

1. Fetch `cacert.der` from the proxy into a temporary directory. By default the proxy is `http://127.0.0.1:8080`. The script tries `http://burp/cert` through the proxy, then `<proxy>/cacert.der`, then `<proxy>/cert`.
2. Convert it to PEM format.
3. Calculate its Android compatible hash with `openssl x509 -subject_hash_old` and name it `<hash>.0`.
4. Back up the existing system certificates into a temporary directory on the device.
5. Mount `tmpfs` over `/system/etc/security/cacerts` to make the CA directory writable.
6. Restore the original certificates and add the fetched CA.
7. Fix ownership, permissions, and SELinux labels so Android accepts the files.
8. On Android 14 and newer, bind mount the updated directory over `/apex/com.android.conscrypt/cacerts` in the shell, Zygote, and every running process mount namespace.
9. Verify that the certificate is present in the active CA store and visible from Zygote.

## Requirements

- `adb` with a connected device
- A running proxy that serves its CA certificate, for example Burp Suite on `127.0.0.1:8080`
- `curl` on the host
- Root access through `adb root`, Magisk or SuperSU `su -c`, or AOSP `su 0`
- `openssl` on the host
- `nsenter` on the device for Android 14 and newer (normally provided by toybox)

## Usage

Fetch the CA from the default proxy at `http://127.0.0.1:8080`:

```bash
./systemcert_install.sh
```

Use a proxy running on another host or port:

```bash
./systemcert_install.sh --proxy=http://192.168.1.50:8080
```

The script no longer uses `--file`. Certificates are fetched from the proxy automatically. DER and PEM encoded X.509 certificates are both accepted.

## Output

The script prints the certificate hash, target directory, and verification details. For example:

```text
[+] Fetching CA certificate from proxy: http://127.0.0.1:8080...
[+] CA certificate fetched
[+] Certificate hash: 9a5ba575
[+] Target directory: /apex/com.android.conscrypt/cacerts
[+] System CA certificate successfully installed!
[+] Certificate: 9a5ba575.0
```

![Script installing the CA and Android Trusted credentials showing PortSwigger CA as a system certificate](.assets/image.png)

## Notes

- The installation uses temporary mounts and is lost after a reboot.
- On Android 14 and newer the active store is `/apex/com.android.conscrypt/cacerts`.
- On older Android versions the active store is `/system/etc/security/cacerts`.
- Restart already running apps if they still do not trust the new certificate. Newly launched apps inherit the updated mount namespace from Zygote.
- Chrome 115 and newer on Android uses the Chrome Certificate Verifier with the Chrome Root Store. It reads locally trusted certificates only from Android's user-added store (`user:` aliases). A CA installed only in the system store is trusted by Android apps and WebView, but Chrome ignores it and reports `ERR_CERT_AUTHORITY_INVALID`. To intercept Chrome, also install the CA under User credentials in Android Settings. Burp can be running correctly while Chrome still rejects the certificate for this reason.
