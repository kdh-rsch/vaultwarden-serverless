# vaultwarden-serverless

[![Build and Publish](https://github.com/kdh-rsch/vaultwarden-serverless/actions/workflows/docker-publish.yml/badge.svg)](https://github.com/kdh-rsch/vaultwarden-serverless/actions/workflows/docker-publish.yml)
[![License: AGPL v3](https://img.shields.io/badge/License-AGPL_v3-blue.svg)](https://www.gnu.org/licenses/agpl-3.0)

Self-hosted [Vaultwarden](https://github.com/dani-garcia/vaultwarden) on **Google Cloud Run** with **$0.00/month operating cost**, using the Cloud Run Free Tier and S3-compatible object storage ([Backblaze B2](https://www.backblaze.com/b2/cloud-storage.html) / [Cloudflare R2](https://www.cloudflare.com/developer-platform/r2/)).

---

## Highlights

- **Embedded Reverse Proxy & Probes:** Binds public port `8080` immediately upon container start. Buffers incoming requests during cold starts to prevent `502 Bad Gateway`, exposes `/healthz` (liveness) and `/ready` (readiness) endpoints, and drains in-flight requests before shutdown.
- **Explicit Sync Verification:** On Cloud Run scale-to-zero (`SIGTERM`), the supervisor stops Vaultwarden to freeze SQLite writes, triggers `litestream sync -wait` over IPC control socket, programmatically verifies remote S3 commit confirmation (`replica_txid == txid`), and tears down the daemon.
- **Fail-Closed Durability:** If database restore fails on startup or if the Litestream replication daemon crashes during runtime, the container halts immediately (`exit 1`) to prevent data divergence and empty database overwrites.
- **Non-Root Execution & Hardened Defaults:** Runs under unprivileged UID/GID `1000:1000` with master password hints and public registration disabled by default.
- **Strict Host Validation & Token Redaction:** Rejects unauthorized `Host` header scanning with `403 Forbidden` and automatically redacts `access_token` and sensitive query parameters from access logs.
- **Unified Structured slog & Cloud Trace:** Parses and correlates logs from Vaultwarden, Litestream, and the Supervisor into unified JSON `slog` entries for Google Cloud Logging, integrating `logging.googleapis.com/trace` from `X-Cloud-Trace-Context`.
- **Client IP Sanitization (XFF):** Sanitizes `X-Forwarded-For` and sets clean `X-Real-IP` headers so Vaultwarden rate-limiting and brute-force protection receive accurate client IPs without proxy hop confusion.
- **Persistent Sessions (Zero-Config RSA):** Generates a 2048-bit RSA key on initial boot, encrypts it via AES-256-GCM, and persists it in your S3 bucket. Mobile and browser extension sessions stay logged in across cold starts without manual key configuration.
- **Native S3 File Storage (Apache OpenDAL):** Builds Vaultwarden from source with `--features sqlite,s3` and automatically configures `ATTACHMENTS_FOLDER`, `SENDS_FOLDER`, and `CONFIG_FILE` under an S3 subpath (`vaultwarden-storage/...`) in your existing bucket. Attachments, Bitwarden Sends, and `/admin` settings persist across scale-to-zero with direct presigned downloads and automatic CSP `ALLOWED_CONNECT_SRC` injection.
- **SLSA v1.0 Build L2 Provenance:** Published GHCR images include Sigstore/OIDC-signed SLSA v1.0 build provenance attestations (`gh attestation verify oci://ghcr.io/kdh-rsch/vaultwarden-serverless:latest --repo kdh-rsch/vaultwarden-serverless`).
- **Static Supervisor Binary:** Supervisor is compiled with `CGO_ENABLED=0` using the latest stable Go toolchain with zero external runtime dependencies.

---

## Architecture

```mermaid
flowchart TD
    Client["Clients (Mobile / Extension / Web)"] -->|HTTPS| CloudRun["Cloud Run (Gen 1 / max-instances=1)"]

    subgraph Container ["Serverless Container (512MiB / Scale-to-Zero)"]
        Supervisor["Go Supervisor & Reverse Proxy (PID 1 :8080)"]
        S3Client["Built-in S3 Client (SigV4)"]
        Litestream["Litestream Daemon"]
        Vaultwarden["Vaultwarden Server (sqlite,s3 / Loopback :8081)"]
        SQLite["/data/db.sqlite3 (WAL Mode)"]
        LocalRSA["/data/rsa_key.pem (0600)"]
        Socket["/tmp/litestream.sock (IPC)"]

        Supervisor -->|1. Generate config & restore DB| Litestream
        Supervisor -->|2. Sync encrypted RSA key| S3Client
        S3Client <-->|AES-256-GCM Decrypt/Encrypt| LocalRSA
        Supervisor -->|3. Start daemon| Litestream
        Supervisor -->|4. Start Vaultwarden + OpenDAL S3 env| Vaultwarden
        Supervisor -->|"5. Reverse Proxy (XFF / Trace / Draining)"| Vaultwarden
        Supervisor -.->|IPC Control & Sync| Socket
        Litestream -.->|Bind Control Socket| Socket
        Vaultwarden -->|Read / Write| SQLite
        Litestream -->|Live WAL Stream & Snapshots| RemoteS3
    end

    RemoteS3[("S3 Storage (Backblaze B2 / Cloudflare R2 / AWS S3)")]
    S3Client <-->|vaultwarden-db/rsa_key.pem.enc| RemoteS3
    Vaultwarden <-->|"OpenDAL S3 (vaultwarden-storage/attachments, sends, config.json)"| RemoteS3
```

---

## Quick Start

### 1. Prerequisites

1. **S3-compatible Bucket:** Create a private bucket in [Backblaze B2](https://www.backblaze.com/b2/cloud-storage.html) or [Cloudflare R2](https://www.cloudflare.com/developer-platform/r2/).
   - Obtain your **Bucket Name**, **S3 Endpoint** (e.g. `s3.us-west-004.backblazeb2.com`), **Access Key ID**, and **Secret Access Key**.
2. **GCP Project:** Enable Cloud Run in your Google Cloud account:
   ```bash
   gcloud services enable run.googleapis.com
   ```

### 2. Deploy to Cloud Run

Replace the environment variables below with your credentials and run:

```bash
# 1. (Optional for updates) Taint active revision to freeze writes and flush S3
# curl -s -f -X POST "https://YOUR_SERVICE_URL/_supervisor/taint" -H "Authorization: Bearer YOUR_SECRET_KEY"

# 2. Deploy new revision without routing traffic (prevents concurrent Litestream writers)
gcloud run deploy vaultwarden \
  --image="ghcr.io/kdh-rsch/vaultwarden-serverless:latest" \
  --region="us-west1" \
  --platform="managed" \
  --allow-unauthenticated \
  --execution-environment="gen1" \
  --memory="512Mi" \
  --cpu="1" \
  --min-instances="0" \
  --max-instances="1" \
  --concurrency="80" \
  --timeout="60s" \
  --port="8080" \
  --no-traffic \
  --startup-probe="httpGet.path=/ready,httpGet.port=8080,periodSeconds=2,failureThreshold=20" \
  --liveness-probe="httpGet.path=/healthz,httpGet.port=8080,periodSeconds=10" \
  --set-env-vars="REPLICA_BUCKET=your-bucket-name" \
  --set-env-vars="REPLICA_ENDPOINT=s3.us-west-004.backblazeb2.com" \
  --set-env-vars="LITESTREAM_ACCESS_KEY_ID=your-access-key-id" \
  --set-env-vars="LITESTREAM_SECRET_ACCESS_KEY=your-secret-access-key" \
  --set-env-vars="SIGNUPS_ALLOWED=true" \
  --set-env-vars="WEBSOCKET_ENABLED=false"

# 3. Atomically shift 100% of live traffic to the latest revision
gcloud run services update-traffic vaultwarden \
  --region="us-west1" \
  --to-latest
```

> [!IMPORTANT]
> - `--max-instances=1` is **strictly required** to prevent concurrent write conflicts on SQLite.
> - Once you have registered your initial account, disable open registrations:
>   ```bash
>   gcloud run services update vaultwarden --region="us-west1" --update-env-vars="SIGNUPS_ALLOWED=false"
>   ```

---

## Configuration Reference

### Storage Credentials (Required)

| Variable | Description | Example |
|---|---|---|
| `REPLICA_BUCKET` | Target S3/B2 bucket name | `my-vault-backups` |
| `REPLICA_ENDPOINT` | S3-compatible host without protocol | `s3.us-west-004.backblazeb2.com` |
| `LITESTREAM_ACCESS_KEY_ID` | Storage access key ID / B2 KeyID | `0042abcd1234...` |
| `LITESTREAM_SECRET_ACCESS_KEY` | Storage secret access key / B2 ApplicationKey | `K004...` |

### Session & Cryptography (Optional)

| Variable | Default | Description |
|---|---|---|
| `RSA_PASSPHRASE` | `""` | Passphrase used to derive the AES-256-GCM encryption key for the backup `rsa_key.pem.enc` in S3. If omitted, it is automatically derived from `LITESTREAM_SECRET_ACCESS_KEY`. |
| `RSA_PRIVATE_KEY_PEM` | `""` | Optional pre-existing 2048-bit RSA private key in PEM format. If not provided, a new key is generated on first run and backed up to S3. |

### Native S3 File Storage (Optional — Enabled by Default)

Vaultwarden is compiled with Apache OpenDAL S3 support (`--features sqlite,s3`). By default, the Supervisor automatically points Vaultwarden's persistent file paths to a subpath inside `REPLICA_BUCKET` using your existing `REPLICA_ENDPOINT` and `LITESTREAM_*` credentials (no credentials are ever embedded in `s3://` URIs):

- `ATTACHMENTS_FOLDER` → `s3://<REPLICA_BUCKET>/<S3_STORAGE_PATH>/attachments?...`
- `SENDS_FOLDER` → `s3://<REPLICA_BUCKET>/<S3_STORAGE_PATH>/sends?...`
- `CONFIG_FILE` → `s3://<REPLICA_BUCKET>/<S3_STORAGE_PATH>/config.json?...`

Explicitly setting `ATTACHMENTS_FOLDER`, `SENDS_FOLDER`, `CONFIG_FILE`, or `AWS_*` overrides these defaults. `ICON_CACHE_FOLDER` and `TMP_FOLDER` intentionally remain local (`/data/...`) to avoid S3 API request overhead.

| Variable | Default | Description |
|---|---|---|
| `S3_STORAGE_ENABLED` | `true` | Automatically configures Vaultwarden native S3 storage for attachments, sends, and `/admin` `config.json`. Set to `false` to keep files on local ephemeral disk. |
| `S3_STORAGE_PATH` | `vaultwarden-storage` | Subpath prefix inside `REPLICA_BUCKET` for persistent files (kept separate from `REPLICA_PATH` used by Litestream). |
| `S3_STORAGE_CLASS` | `STANDARD` | S3 storage class header passed to OpenDAL (`STANDARD` works on B2, R2, MinIO, and AWS S3; AWS S3 users may set `INTELLIGENT_TIERING`). |
| `S3_VIRTUAL_HOST_STYLE` | `false` | Uses path-style addressing (`false`) by default for universal B2/R2/MinIO/AWS compatibility. Set `true` for virtual-hosted-style endpoints. |

> [!TIP]
> For downloading attachments or Sends directly from the **Web Vault** in a browser, configure a CORS rule on your S3 bucket allowing `GET` requests from your `DOMAIN` origin. The Supervisor automatically appends your HTTPS S3 endpoint to `ALLOWED_CONNECT_SRC` for CSP compliance. See [Operations Guide](docs/OPERATIONS.md#8-data-durability--native-s3-file-storage) for CORS examples.

### Replication & Supervisor (Optional)

| Variable | Default | Description |
|---|---|---|
| `REPLICA_PATH` | `vaultwarden-db` | Root folder path inside the bucket for database files and encrypted keys. |
| `REPLICA_REGION` | Auto-detected | S3 region. Inferred automatically from endpoint (e.g. `us-west-004` for B2, `auto` for R2). |
| `DB_PATH` | `/data/db.sqlite3` | Local container path for SQLite database. |
| `DATA_FOLDER` | `/data` | Local container path for Vaultwarden data. |
| `SYNC_INTERVAL` | `1s` | Interval between Litestream WAL replication checks. |
| `SNAPSHOT_INTERVAL` | `12h` | Interval between full database snapshot uploads. |
| `RETENTION` | `168h` (7 days) | Point-in-time recovery (PITR) retention window. |
| `L0_RETENTION_CHECK_INTERVAL` | `15m` | Interval for Litestream to check and purge compacted L0 files. Set to 15m to avoid excessive S3/B2 `ListObjectsV2` calls (Class C limit protection). |
| `STARTUP_TIMEOUT` | `30s` | Maximum duration the reverse proxy buffers incoming requests while waiting for Vaultwarden to initialize during cold starts. |
| `SHUTDOWN_TIMEOUT` | `10s` | Maximum grace period for graceful teardown (Vaultwarden drain + explicit sync + daemon shutdown). |
| `STRICT_HOST` | `false` | When `true`, enforces strict Host header matching against `DOMAIN` (blocks raw IP / Shodan scanner requests with 403). |
| `ALLOWED_HOSTS` | `""` | Comma-separated whitelist of allowed Host headers (e.g. `vault.example.com`). Automatically enables strict host checking. |
| `LITESTREAM_SOCKET_PATH` | `/tmp/litestream.sock` | Path to Unix domain socket for IPC control and explicit sync verification. |

### Common Vaultwarden Features

| Variable | Default | Description |
|---|---|---|
| `DOMAIN` | `""` | Base URL of your vault (e.g. `https://vault.example.com`). Required for WebAuthn, Passkeys, and invite tokens. |
| `SIGNUPS_ALLOWED` | `true` | Allows new user registration. Set to `false` after initial setup. |
| `INVITATIONS_ALLOWED` | `true` | Allows inviting users even when signups are disabled. |
| `SHOW_PASSWORD_HINT` | `false` | Shows master password hint on login page. |
| `WEBSOCKET_ENABLED` | `false` | Keep `false` on serverless. When disabled, the embedded reverse proxy immediately blocks WebSocket upgrade and Long-Polling requests (preventing 60s client hangs and keeping scale-to-zero operational). |
| `WEBSOCKET_DISABLED_STATUS_CODE` | `404` | HTTP status code returned when WebSocket or long-polling requests are blocked while WebSockets are disabled (e.g. `404`, `400`, `403`). |

### Real-Time Push Notifications (Serverless-Friendly Sync)

Replaces persistent WebSockets with official Bitwarden push notifications (iOS/Android) via Apple APNs and Google FCM. See [Operations Guide](docs/OPERATIONS.md#1-real-time-push-notifications) for details.

| Variable | Default | Description |
|---|---|---|
| `PUSH_ENABLED` | `false` | Set to `true` to enable push notifications. |
| `PUSH_INSTALLATION_ID` | `""` | Installation ID from [bitwarden.com/host](https://bitwarden.com/host/). |
| `PUSH_INSTALLATION_KEY` | `""` | Installation Key from [bitwarden.com/host](https://bitwarden.com/host/). |
| `PUSH_RELAY_URI` | `https://push.bitwarden.com` | Push relay endpoint (`https://push.bitwarden.eu` for EU accounts). |

### SMTP & Email Alerts (Optional)

Enables new device login alerts, email 2FA verification codes, and password hints.

| Variable | Default | Description |
|---|---|---|
| `SMTP_HOST` | `""` | SMTP server host (e.g. `smtp.gmail.com`, `smtp-relay.brevo.com`). |
| `SMTP_FROM` | `""` | Sender address (e.g. `vault@example.com`). |
| `SMTP_PORT` | `587` | Port (`587` for STARTTLS, `465` for SSL). |
| `SMTP_SECURITY` | `starttls` | Encryption mode: `starttls`, `force_tls`, or `off`. |
| `SMTP_USERNAME` | `""` | SMTP username. |
| `SMTP_PASSWORD` | `""` | SMTP password or App Password. |

### Logging (Optional)

| Variable | Default | Description |
|---|---|---|
| `LOG_FORMAT` | `json` | Structured output format: `json` (for GCP Cloud Logging) or `text`. |
| `LOG_LEVEL` | `INFO` | Minimum log severity filter: `DEBUG`, `INFO`, `WARN`, `ERROR`. |

---

## Operations & Disaster Recovery

For complete runbooks, disaster recovery procedures, and operational guides, see **[docs/OPERATIONS.md](docs/OPERATIONS.md)**:

- **[Disaster Recovery & Local Database Restore](docs/OPERATIONS.md#2-disaster-recovery--local-database-restore)**: Extracting and inspecting SQLite backups locally from S3 using `litestream restore`.
- **[Point-in-Time Recovery (PITR)](docs/OPERATIONS.md#3-point-in-time-recovery-pitr)**: Restoring to an exact second in case of accidental deletions.
- **[Decrypting Remote RSA Keys Locally](docs/OPERATIONS.md#4-decrypting-remote-rsa-keys-locally)**: Python script to decrypt `rsa_key.pem.enc` on your workstation.
- **[WebAuthn, Passkeys & Custom Domains](docs/OPERATIONS.md#5-webauthn-passkeys--custom-domains)**: Setting `DOMAIN` prior to registering hardware security keys.
- **[Safe Zero-Conflict Deployments](docs/OPERATIONS.md#6-safe-zero-conflict-deployments)**: Deploying revisions without overlapping Litestream writers.
- **[Native S3 File Storage & Bucket CORS](docs/OPERATIONS.md#8-data-durability--native-s3-file-storage)**: Bucket layout, durability guarantees, presigned downloads, and CORS setup for Web Vault.
- **[Admin Token Security (Argon2)](docs/OPERATIONS.md#9-admin-token-security--argon2-phc-hashes)**: Hardening the `/admin` portal with cryptographic Argon2id PHC hashes.
- **[Subpath / Subdir Deployment](docs/OPERATIONS.md#10-subpath--subdir-deployment-defense-in-depth)**: Hosting Vaultwarden under an obscure path to hide from public scanners.
- **[Strict Host Validation](docs/OPERATIONS.md#11-strict-host-validation--scanner-mitigation)**: Blocking raw IP and unauthorized host requests with 403 Forbidden.
- **[Non-Root Security](docs/OPERATIONS.md#12-non-root-container-security)**: Unprivileged UID 1000 container isolation and automatic access token log redaction.

---

## Building Locally

Use [`build.sh`](build.sh) to run unit tests, inspect upstream versions, or build the container image (compiling Vaultwarden from source with `--features sqlite,s3` via Docker Buildx):

```bash
# Check pinned Dockerfile versions against latest upstream releases
./build.sh --check-versions

# Run Go & Python unit tests + static cross-compilation checks (no Docker required)
./build.sh --test-only

# Build a local host-architecture container image (reproducible pinned versions)
./build.sh

# Resolve latest upstream Vaultwarden, Rust, Litestream, and Go versions and push multi-arch
./build.sh --latest --image ghcr.io/YOUR_GITHUB_ID/vaultwarden-serverless --push
```

---

## Secrets Management

For production environments, prefer storing sensitive values in **GCP Secret Manager** rather than plain environment variables:
```bash
gcloud run deploy vaultwarden \
  --set-secrets="LITESTREAM_SECRET_ACCESS_KEY=my-b2-secret:latest" \
  ...
```

---

## License

This project is licensed under the [GNU AGPLv3](LICENSE).

