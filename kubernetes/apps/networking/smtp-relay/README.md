# SMTP relay

The ClusterIP Service accepts mail from cluster clients on three ports:

| Port | Connection | Client setting |
| --- | --- | --- |
| 25 | Existing SMTP behavior | Keep the current client configuration |
| 587 | SMTP with required STARTTLS | Require STARTTLS and verify the server certificate |
| 465 | TLS from the start of the connection | Enable implicit TLS and verify the server certificate |

The certificate covers `smtp.${PUBLIC_DOMAIN}`. Replace `${PUBLIC_DOMAIN}` with
the value configured for the cluster. CoreDNS rewrites this name to
`smtp-relay.networking.svc.cluster.local` for clients that use cluster DNS.
The relay remains private. No public DNS record is added.

For ports 587 and 465, use `smtp.${PUBLIC_DOMAIN}` as the SMTP host with
cluster DNS, or connect to `smtp-relay.networking.svc.cluster.local`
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

After CoreDNS has applied the rewrite, check the client DNS path from a cluster
client. Replace the example name with the actual certificate name:

```sh
SMTP_TLS_NAME=smtp.example.com
nslookup "${SMTP_TLS_NAME}"
nslookup smtp-relay.networking.svc.cluster.local
openssl s_client -starttls smtp -connect "${SMTP_TLS_NAME}:587" \
  -servername "${SMTP_TLS_NAME}" -verify_hostname "${SMTP_TLS_NAME}" -verify_return_error
openssl s_client -connect "${SMTP_TLS_NAME}:465" \
  -servername "${SMTP_TLS_NAME}" -verify_hostname "${SMTP_TLS_NAME}" -verify_return_error
```

Both DNS lookups must return the relay Service IP. Both TLS connections must
pass certificate verification. Clients that use another DNS resolver need a
separate DNS configuration to reach this private Service.
