# Architecture, AWS Network Topology & Gateway Routing

This document describes the end-to-end request flow, AWS VPC & S3 infrastructure managed via Terraform, container memory allocation on `t3.micro` instances, and edge security enforced by the Nginx Gateway.

---

## 1. End-to-End Request Flow & AWS VPC Topology

In production, all client traffic enters through a single HTTPS origin (`https://what2watch.duckdns.org`) terminated at the **Nginx Edge Gateway**. Serving both the React SPA (`/`) and the Spring Boot REST/SSE API (`/api/*`) behind the same reverse proxy eliminates browser cross-origin issues in production, while explicit `FRONTEND_ORIGINS` CORS configuration supports local Vite development (`http://localhost:5173`). User profile avatars are stored in a **private AWS S3 bucket** and rendered directly by the browser via short-lived presigned URLs (`AVATAR_URL_TTL=1h`).

```mermaid
flowchart LR
    Users(["👤 End Users / QA<br/>(Browser)"])
    TMDB(["🎬 TMDB REST API<br/>(api.themoviedb.org)"])

    subgraph AWS ["☁️ AWS Cloud (eu-central-1) — Custom VPC 10.0.0.0/16"]
        EIP["🌐 Static Elastic IP<br/>(what2watch.duckdns.org)"]
        S3[("🪣 Private AWS S3 Bucket<br/>(User Avatars | Presigned URLs)")]

        subgraph PubSub ["Public Subnet (10.0.1.0/24)"]
            subgraph AppEC2 ["🖥️ App EC2: t3.micro (1GB RAM + 2GB Swap)<br/>Attached IAM Instance Profile (IMDSv2)"]
                subgraph DockerNet ["🐳 app-network (Isolated Bridge)"]
                    GW["moviematch_gateway<br/>Nginx 1.27 TLS, SSE & Rate Limit<br/>(:80→301, :443 | Limit: 64M)"]
                    FE["moviematch_frontend<br/>React 19 + Vite SPA<br/>(:80 | Limit: 64M)"]
                    BE["moviematch_backend<br/>Spring Boot 3.5 / Java 21<br/>(:8080 | Limit: 680M)"]
                    NE["moviematch_node_exporter<br/>Host Metrics<br/>(:9100 | Limit: 32M)"]
                end
            end

            MonEC2["📊 Monitoring EC2: t3.micro<br/>Prometheus :9090 | Grafana :3000<br/>Uptime Kuma :3001"]
        end

        subgraph PrivSub ["Private Subnets (10.0.2.0/24 & 10.0.3.0/24) — Isolated Data Tier"]
            RDS[("🗄️ AWS RDS MySQL 8.4 LTS<br/>db.t3.micro | 20GB gp3<br/>(:3306 | rds_sg only)")]
        end
    end

    Users ==>|"HTTPS :443"| EIP
    Users -.->|"HTTPS :443 (Presigned Avatar URLs)"| S3
    EIP ==>|"web_sg (:80, :443, :22)"| GW
    GW -->|"GET /"| FE
    GW -->|"/api/*, /api/rooms/*/events (SSE) & /swagger-ui/*"| BE
    BE ==>|"JDBC :3306 (Private Routing)"| RDS
    BE -.->|"HTTPS :443 (IAM Role / IMDSv2)"| S3
    BE -.->|"HTTPS :443 (Sync Title Catalog)"| TMDB
    MonEC2 -.->|"Private VPC Scrape (:9100, :8080/actuator)"| DockerNet

    style AWS fill:#1a202c,stroke:#4a5568,stroke-width:2px,color:#fff
    style PubSub fill:#2d3748,stroke:#63b3ed,stroke-width:1px,color:#fff
    style AppEC2 fill:#1e293b,stroke:#94a3b8,stroke-width:1px,color:#fff
    style DockerNet fill:#0f172a,stroke:#38bdf8,stroke-dasharray: 5 5,color:#fff
    style PrivSub fill:#2c1a2e,stroke:#f687b3,stroke-width:1px,color:#fff
    style GW fill:#065f46,stroke:#34d399,color:#fff
    style FE fill:#1e3a8a,stroke:#60a5fa,color:#fff
    style BE fill:#1e3a8a,stroke:#60a5fa,color:#fff
    style NE fill:#334155,stroke:#94a3b8,color:#fff
    style MonEC2 fill:#312e81,stroke:#818cf8,color:#fff
    style RDS fill:#701a75,stroke:#f472b6,color:#fff
    style S3 fill:#7c2d12,stroke:#fb923c,color:#fff
```

### Room Lifecycle & Client-Server Synchronization
1. **Room Creation & Join (`POST /api/rooms`, `POST /api/rooms/{code}/join`):** Strictly rate-limited at the Nginx edge (`api_room_write`) to prevent room exhaustion and brute-force code guessing.
2. **Real-Time Lobby SSE (`GET /api/rooms/{code}/events`):** Lobby participants receive instant state updates (`ready`, `room.changed`) and 15-second `:heartbeat` frames over an unbuffered `text/event-stream` connection protected by per-IP concurrent connection limits (`sse_conn`).
3. **Active Voting & Fallback Polling (`/api/rooms/{code}/*`):** General API calls and automatic 3-second polling fallback (if SSE disconnects) are routed through the high-throughput `api_general` rate-limit zone.

---

## 2. Terraform IaC Resources (`terraform/`)

All cloud resources are declaratively provisioned in `terraform/main.tf` and `terraform/s3_avatars.tf`:

| Resource Type | Identifier / Name | Specification & Security Posture |
| :--- | :--- | :--- |
| **VPC & Subnets** | `team262-app-vpc` | `10.0.0.0/16` with DNS support; 1 Public Subnet (`10.0.1.0/24`) and 2 Private Subnets (`10.0.2.0/24`, `10.0.3.0/24`) across two Availability Zones. |
| **Primary App VM** | `team262-app-ec2` | Ubuntu 22.04 LTS (`t3.micro`), static Elastic IP (`team262-app-eip`), `20 GB` encrypted GP3 root volume, IMDSv2 enforced (`http_tokens = "required"`, `http_put_response_hop_limit = 2` for Docker containers), attached `team262-app-app-ec2-profile` IAM Instance Profile. |
| **Monitoring VM** | `team262-app-monitoring-ec2` | Ubuntu 22.04 LTS (`t3.micro`), `10 GB` encrypted GP3 volume. Combined with App EC2 (`20 GB + 10 GB = 30 GB`), stays strictly within the AWS Free Tier EBS limit. |
| **Database (RDS)** | `team262-app-db` | MySQL `8.4` LTS (`db.t3.micro`), `20 GB` encrypted GP3, Single-AZ, `publicly_accessible = false`. Enforces `utf8mb4` & `utf8mb4_unicode_ci` via `aws_db_parameter_group`. |
| **Private S3 Bucket** | `team262-app-avatars-<account_id>` | Regional private bucket (`eu-central-1`) with `Block all public access` enabled, `BucketOwnerEnforced` (ACLs disabled), `AES256` server-side encryption, and a 7-day incomplete multipart upload lifecycle rule. |
| **EC2 IAM Role** | `team262-app-app-ec2-role` | Keyless authentication via EC2 Instance Profile (zero static AWS keys in `.env`). Least-privilege inline policy granting `s3:PutObject`, `s3:GetObject`, and `s3:DeleteObject` strictly on `arn:aws:s3:::team262-app-avatars-<account_id>/*`. |
| **App Firewall** | `team262-app-sg` (`web_sg`) | **Public Ingress:** TCP `22` (SSH), `80` (HTTP), `443` (HTTPS).<br>**Internal VPC Ingress:** TCP `8080` (Actuator) and `9100` (Node Exporter) inline from `monitoring_sg`. |
| **RDS Firewall** | `team262-app-rds-sg` | **Private Ingress:** TCP `3306` exclusively from `team262-app-sg` (App EC2). Zero public internet access. |
| **Monitoring Firewall** | `team262-app-monitoring-sg` | **Public Ingress:** TCP `22` (SSH), `3000` (Grafana UI), `3001` (Uptime Kuma UI). |

### Host Bootstrapping (`scripts/bootstrap.sh`)
Both EC2 instances execute `scripts/bootstrap.sh` via `user_data` during first boot:
1. Allocates a **2 GB Swap file** (`/swapfile`) with `vm.swappiness=10` to protect the JVM and Docker daemon from Linux OOM Killer spikes on `1 GB RAM` (`t3.micro`) hosts.
2. Installs official **Docker Engine & Docker Compose plugin**.
3. Configures `/etc/docker/daemon.json` with `json-file` log rotation (`max-size: 10m`, `max-file: 3`) to prevent disk space exhaustion.

---

## 3. Container Memory Budgets (`compose/docker-compose.yml`)

Every container enforces hard Docker memory limits calibrated for a `t3.micro` instance (`1024 MB` physical RAM + `2048 MB` swap):

| Container Name | Image | Profile | Port Mapping | Memory Limit | Runtime / JVM Optimization |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `moviematch_gateway` | `nginx:1.27-alpine` | default (all) | `80:80`, `443:443` | **64 MB** | Read-only Let's Encrypt mounts; `proxy_buffers 16 16k` for static assets |
| `moviematch_frontend` | `team262-frontend` | default (all) | `80` (internal) | **64 MB** | Multi-stage static React/Vite build served by Nginx |
| `moviematch_backend` | `team262-backend` | default (all) | `8080:8080` | **680 MB** | `-XX:MaxRAMPercentage=70.0 -XX:+UseG1GC`; keyless AWS SDK IMDSv2 auth |
| `moviematch_node_exporter`| `prom/node-exporter:v1.8.2`| default (all) | `9100:9100` | **32 MB** | Read-only host `/proc`, `/sys`, `/` mounts |
| `moviematch_mysql` | `mysql:8.0` | `local` only | `127.0.0.1:3306:3306`| **256 MB** | `--performance_schema=OFF --innodb_buffer_pool_size=64M` |

*Total Production App EC2 Footprint:* $64 + 64 + 680 + 32 = 840\text{ MB}$, leaving $\sim 184\text{ MB}$ of physical RAM plus $2\text{ GB}$ swap for the Linux kernel and system services.

---

## 4. Nginx Gateway Routing, SSL/TLS & Rate Limiting

The Edge Gateway loads `compose/nginx/nginx.conf` in production and `compose/nginx/nginx.local.conf` in local development (`COMPOSE_PROFILES=local`), maintaining full Dev/Prod parity for SSE streaming, CSP headers, and token log protection.

### SSL/TLS & Security Headers
- **TLS Termination:** Listens on `443 ssl` with `http2 on`, using Let's Encrypt certificates (`/etc/letsencrypt/live/what2watch.duckdns.org/`). Port `80` serves `/gateway-health` locally and redirects all other HTTP requests (`301`) to HTTPS.
- **Security Headers:** Enforces `Strict-Transport-Security` (HSTS, 1 year), `X-Frame-Options: SAMEORIGIN`, `X-Content-Type-Options: nosniff`, `Referrer-Policy: strict-origin-when-cross-origin`, `Permissions-Policy`, and a strict `Content-Security-Policy` permitting TMDB poster images (`https://image.tmdb.org`), private S3 presigned avatar URLs (`https://team262-app-avatars-396926824044.s3.eu-central-1.amazonaws.com`), and GDPR-gated Google Analytics.

### Differentiated API Rate Limiting, SSE Concurrency & QA Bypass
When a client exceeds request or connection limits (`limit_req_status 429` / `limit_conn_status 429`), Nginx returns **HTTP `429 Too Many Requests`** (with `Retry-After: 10` and `Cache-Control: no-store`) formatted to match the Backend `ErrorResponse` JSON contract:
```json
{"code":"TOO_MANY_REQUESTS","message":"Rate limit exceeded. Please wait a moment and try again.","fieldErrors":[]}
```

| Zone Name | Limit Type | Target Endpoints | Production Limit (`nginx.conf`) | Local Limit (`nginx.local.conf`) | Key / Bypass Logic |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `api_room_write` | `limit_req` | `POST /api/rooms`<br>`POST /api/rooms/{code}/join` | `10 req/min` (`burst=5 nodelay`) | `120 req/min` (`burst=30 nodelay`) | Applies **only** to `POST` requests. `GET` requests and automated QA requests with `X-QA-Bypass: team262-qa` evaluate to `""` (bypassed). |
| `api_general` | `limit_req` | `/api/*` (incl. fallback polling), `/swagger-ui/`, `/v3/api-docs` | `10 req/sec` (`burst=30 nodelay`) | `50 req/sec` (`burst=50 nodelay`) | Keyed by client IP (`$binary_remote_addr`). |
| `sse_conn` | `limit_conn` | `GET /api/rooms/{code}/events` | `20` concurrent streams/IP | `50` concurrent streams/IP | Keyed by client IP (`$binary_remote_addr`) to protect Tomcat threads from slowloris/socket exhaustion. |

### Gateway Route Table & Privacy/Actuator Protection
- `= /gateway-health` $\rightarrow$ Returns `200 "Gateway OK\n"` (access log disabled).
- `~ ^/(api/)?actuator(/.*)?$` $\rightarrow$ Blocks public internet access to Spring Boot Actuator with HTTP `403 FORBIDDEN` JSON (`Actuator endpoints are restricted to internal VPC network.`).
- `~ ^/api/rooms/[^/]+/events$` $\rightarrow$ Enforces `sse_conn`, strips `/api/`, clears `Connection ""`, disables `proxy_buffering`, `proxy_cache`, and `gzip`, and sets `1h` read/send timeouts for real-time Lobby SSE streaming.
- `~ ^/api/rooms(/([^/]+/join)?)?$` $\rightarrow$ Enforces `api_room_write` + `api_general`, strips `/api/`, and proxies to `http://backend:8080`.
- `= /api/auth/reset-password/check` & `= /reset-password` $\rightarrow$ Disables `access_log` so one-time password reset tokens in query strings never leak into Nginx logs.
- `/api/` $\rightarrow$ Enforces `api_general`, sets `75s` read/send timeouts (accommodating the `60s` frontend room-start timeout), and proxies to `http://backend:8080/`.
- `/swagger-ui/` & `/v3/api-docs` $\rightarrow$ Proxies OpenAPI documentation to `http://backend:8080`.
- `/` $\rightarrow$ Proxies all remaining traffic to the React SPA container (`http://frontend:80`) with `proxy_buffers 16 16k` to keep static assets in RAM.