# SMTP relay

The ClusterIP Service accepts mail from cluster clients on three ports:

| Port | Connection | Client setting |
| --- | --- | --- |
| 25 | Existing SMTP behavior | Keep the current client configuration |
| 587 | SMTP with required STARTTLS | Require STARTTLS and verify the server certificate |
| 465 | TLS from the start of the connection | Enable implicit TLS and verify the server certificate |

The certificate covers `smtp.${PUBLIC_DOMAIN}`. Replace `${PUBLIC_DOMAIN}` with
the value configured for the cluster. This configuration does not add a DNS
record or change CoreDNS. The relay remains private.

For ports 587 and 465, configure a DNS name that matches the certificate and
resolves to the relay, or connect to `smtp-relay.networking.svc.cluster.local`
and configure the TLS server name separately as `smtp.${PUBLIC_DOMAIN}`. The
second option requires client support for a separate TLS server name. The
certificate does not cover the `.svc.cluster.local` name. Keep certificate
verification enabled. Existing clients can keep the service name and port 25.

cert-manager issues a dedicated Let's Encrypt certificate into the
`smtp-relay-tls` Secret in `networking`. DNS-01 validation does not require public
access to the relay. The Secret is mounted only in the relay; clients use their
normal public CA trust store. Reloader restarts the relay when the certificate
Secret changes. The first rollout needs the certificate to be issued before the
pod can start.

The image runs `app/tls-listeners.sh` through its `/docker-init.d/` startup hook.
The script configures TLS only for ports 587 and 465. It does not change the port
25 listener, global TLS settings, relay permissions, or the Resend connection.
Client TLS is configured separately from the connection to Resend.

After deployment, run these checks from a cluster client with OpenSSL. Set
`SMTP_TLS_NAME` to the actual certificate name first. These checks connect to
the Service directly and verify the certificate name separately:

```sh
SMTP_TLS_NAME=smtp.example.com
openssl s_client -starttls smtp -connect smtp-relay.networking.svc.cluster.local:587 \
  -servername "${SMTP_TLS_NAME}" -verify_hostname "${SMTP_TLS_NAME}" -verify_return_error
openssl s_client -connect smtp-relay.networking.svc.cluster.local:465 \
  -servername "${SMTP_TLS_NAME}" -verify_hostname "${SMTP_TLS_NAME}" -verify_return_error
```

Both connections must pass certificate verification. Check that port 587 rejects
mail before STARTTLS, that existing clients can still send on port 25, and that
the served certificate changes after a certificate renewal and relay restart.
