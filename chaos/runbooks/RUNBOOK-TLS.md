# Runbook: TLS handshake failures

**Symptom:** clients log `SSL certificate problem: certificate has expired` or
`no alternative certificate subject name matches target host name`; HTTP 5xx from a proxy in front.
Drill: `chaos/infra/tls-drill.sh expired|wrong-san`.

## 1. Confirm (≤ 2 min)
```bash
kubectl -n drill logs deploy/tls-client --tail=5          # the client's own error text
```

## 2. Look at the certificate the server actually serves
Not the one in Git or in the Secret: the one on the wire.
```bash
kubectl -n drill port-forward svc/tls-demo 8443:443 &
openssl s_client -connect 127.0.0.1:8443 -servername tls-demo.drill.svc.cluster.local </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates -ext subjectAltName
```
Read it in this order:
| Check | Field | Failure looks like |
|---|---|---|
| Expiry | `notBefore` / `notAfter` | `notAfter` is in the past (or `notBefore` in the future → clock skew, see RUNBOOK-CLOCK-SKEW) |
| Hostname | `X509v3 Subject Alternative Name` | the name the client dials is not listed (CN is ignored by modern clients) |
| Chain | `issuer`, `Verify return code` in full `s_client` output | `unable to get local issuer certificate` → missing intermediate or wrong CA bundle |

Full verification against the CA the client trusts:
```bash
openssl s_client -connect 127.0.0.1:8443 -servername tls-demo.drill.svc.cluster.local \
  -CAfile chaos/infra/.tls/ca.crt </dev/null 2>/dev/null | grep "Verify return code"
```

## 3. Compare with what is stored
```bash
kubectl -n drill get secret tls-demo-cert -o jsonpath='{.data.tls\.crt}' | base64 -d | openssl x509 -noout -dates -ext subjectAltName
```
Secret fine but wire wrong → the server has not reloaded (nginx reads certs at start). Both wrong → bad issuance.

## 4. Mitigate
`chaos/infra/tls-drill.sh restore` (new valid cert + rollout restart). In production: cert-manager renews
automatically; the incident is usually a failed renewal (DNS-01/HTTP-01 challenge, rate limit) or a pod that
never reloaded.

## 5. Prevent
- Alert before expiry, not after: blackbox_exporter `probe_ssl_earliest_cert_expiry - time() < 14*24*3600`.
- Renew at 2/3 of lifetime; reload on Secret change (Reloader, or a server that watches files).
