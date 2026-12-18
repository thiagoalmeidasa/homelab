#!/bin/sh
# The image sources this hook. Keep shell options and variables in a subshell.
(
set -eu

# Replace submission listeners supplied by the image, including their aliases.
# Leave the SMTP listener on port 25 and the global TLS settings unchanged.
postconf -M | while read -r service type rest; do
    case "$service/$type" in
        submission/inet|submissions/inet|smtps/inet|587/inet|465/inet)
            postconf -MX "$service/$type"
            ;;
    esac
done

postconf -M '587/inet=587 inet n - n - - smtpd'
postconf -M '465/inet=465 inet n - n - - smtpd'

postconf -P '587/inet/smtpd_tls_security_level=encrypt'
postconf -P '587/inet/smtpd_tls_wrappermode=no'
postconf -P '587/inet/smtpd_tls_cert_file=/etc/postfix/tls/tls.crt'
postconf -P '587/inet/smtpd_tls_key_file=/etc/postfix/tls/tls.key'

postconf -P '465/inet/smtpd_tls_security_level=encrypt'
postconf -P '465/inet/smtpd_tls_wrappermode=yes'
postconf -P '465/inet/smtpd_tls_cert_file=/etc/postfix/tls/tls.crt'
postconf -P '465/inet/smtpd_tls_key_file=/etc/postfix/tls/tls.key'
)
