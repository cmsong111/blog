---
title: "Running LLDAP as a lightweight homelab directory service"
description: "Deploy Rust-based LLDAP with Docker Compose, PostgreSQL, and an internal bridge network to centralize homelab user accounts and RBAC groups."
date: 2026-10-17 10:00:00 +0900
tags: [docker-compose, homelab, sso, postgresql]
alt_url: /posts/lldap-lightweight-directory-service-homelab/
mermaid: true
---

> Maintaining separate logins across Portainer, Gitea, Outline, and monitoring tools quickly becomes a security headache. Here is how I deploy LLDAP with Docker Compose, back it with PostgreSQL, and isolate LDAP traffic on an internal Docker network.

> Tested with LLDAP (`lldap/lldap:stable`), Docker Compose v2, and PostgreSQL 17.
{: .prompt-info }

---

## Why a homelab needs a lightweight directory

Once a homelab grows past three or four web apps—[Portainer](/en/posts/portainer-business-docker-container-git-stacks/), [Gitea](/en/posts/gitea-rootless-docker-actions-runner-cicd/), [Outline](/en/posts/outline-wiki-self-hosted-oidc-sso-setup/), and monitoring dashboards—local per-app accounts fall apart fast:

- Changing a password means logging into half a dozen dashboards one by one.
- Usernames drift across services because each app enforces different rules.
- Offboarding a family member or collaborator is error-prone, leaving stale credentials behind in forgotten services.

**LDAP (Lightweight Directory Access Protocol)** solves this by acting as a single source of truth for users and groups. Downstream apps or an SSO gateway query the directory to verify credentials and read group memberships. The catch is that traditional directory servers like OpenLDAP or FreeIPA—or full-blown identity providers like Keycloak—carry heavy operational overhead for a personal server.

| Criterion | OpenLDAP / FreeIPA | Keycloak | LLDAP |
| :--- | :--- | :--- | :--- |
| **Primary role** | Enterprise directory (POSIX, Kerberos) | Full IdP (OIDC, SAML, directory) | Lightweight LDAP directory for web auth |
| **Admin UI** | External tool needed (phpLDAPadmin) | Built-in console (dense configuration) | Clean built-in web UI out of the box |
| **Schema & setup** | Manual LDIF and object classes | Complex realms, clients, and flows | Opinionated web-auth schema ready immediately |
| **Footprint** | Moderate to heavy (FreeIPA prefers a VM) | Higher JVM memory baseline | Small Rust binary with low memory usage |
| **Best fit** | Corporate Linux host login integration | Large orgs needing SAML and custom flows | Homelabs paired with Authelia or native LDAP apps |

**LLDAP (Light LDAP)** strips away legacy LDAP ceremony. Written in Rust, it speaks standard LDAP v3 for authentication and group lookups, ships with a clean web UI for managing accounts, and skips manual LDIF files and `inetOrgPerson` boilerplate.

**When not to use LLDAP**: LLDAP is intentionally scoped to web authentication and group lookups. Don't pick it if you need full Linux host SSH login (`PAM`/`NSS` with `posixAccount` UIDs and GIDs), Kerberos tickets, or Windows Active Directory Group Policy—use FreeIPA or Samba AD for those workloads. Likewise, if you want a single container to handle both user storage and native OIDC/SAML issuance without pairing a separate SSO portal like Authelia, Keycloak or Authentik may simplify your topology at the cost of extra RAM.

---

## Architecture and internal network isolation

LLDAP exposes two ports: the web admin portal on `17170` and the LDAP protocol endpoint on `3890`. There is no reason to publish port `3890` to the internet or even to the Docker host. LDAP queries travel over an **`internal: true`** Docker bridge network (`identity_backend`) that LLDAP shares with [Authelia](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/).

```mermaid
flowchart TD
    Admin["Admin Browser"] -->|"HTTPS (id.namju.kim)"| NPM["Nginx Proxy Manager"]
    NPM -->|"proxy_network (17170)"| LLDAP["LLDAP Container"]
    Authelia["Authelia SSO"] -->|"identity_backend (3890)"| LLDAP
    LLDAP -->|"database_network (5432)"| PG["PostgreSQL (lldap DB)"]
```

Under the hood, an authentication check from Authelia runs in two steps over port `3890`. First, Authelia binds with its service account and searches `ou=people` to resolve the incoming username or email to a full Distinguished Name (DN). Second, Authelia attempts an LDAP bind using that user's DN and submitted password, then reads the `memberOf` attributes to evaluate access rules. LLDAP translates those LDAP v3 queries directly into PostgreSQL lookups, giving you durable relational storage without managing legacy LMDB or BerkeleyDB directory files.

Three Docker bridge networks carry different traffic:

- **`proxy_network`**: Connects Nginx Proxy Manager to LLDAP's web UI (`https://id.namju.kim`, port `17170`).
- **`identity_backend` (`internal: true`)**: A pure internal bridge with no default internet gateway. Plaintext LDAP traffic between Authelia and LLDAP stays on the Docker host. LLDAP also joins `proxy_network` and `database_network`, so this doesn't stop other containers on those networks from reaching port `3890`. I cover ways to narrow that access in [my homelab network design](/en/posts/homelab-docker-compose-stacks-network-design/).
- **`database_network`**: Connects LLDAP to the isolated `lldap` database provisioned in my [shared PostgreSQL and Redis stack](/en/posts/homelab-v2-postgresql-redis-database-stack/).

---

## Docker Compose configuration and secrets

LLDAP can run on an embedded SQLite database out of the box, which works fine for quick tests. Since my homelab already runs a central PostgreSQL instance with scheduled backups, pointing `LLDAP_DATABASE_URL` to PostgreSQL keeps backup and recovery consistent across the entire stack. Here is the LLDAP service definition from `identity/docker-compose.yaml`:

```yaml
# identity/docker-compose.yaml (LLDAP excerpt)
name: identity

services:
  lldap:
    image: lldap/lldap:stable
    container_name: lldap
    restart: unless-stopped
    environment:
      TZ: Asia/Seoul

      # LDAP Base DN and bootstrap admin account
      LLDAP_LDAP_BASE_DN: "dc=namju,dc=kim"
      LLDAP_LDAP_USER_DN: "admin"
      LLDAP_LDAP_USER_EMAIL: "${LLDAP_ADMIN_EMAIL}"
      LLDAP_LDAP_USER_PASS: "${LLDAP_ADMIN_PASSWORD:?required}"

      # JWT signing secret and encryption seed (openssl rand -hex 32)
      LLDAP_JWT_SECRET: "${LLDAP_JWT_SECRET:?required}"
      LLDAP_KEY_SEED: "${LLDAP_KEY_SEED:?required}"

      # Public web UI URL
      LLDAP_HTTP_URL: "https://id.namju.kim"

      # PostgreSQL connection string
      LLDAP_DATABASE_URL: "postgres://lldap_user:${LLDAP_DB_PASSWORD}@postgres:5432/lldap"

    volumes:
      - lldap_data:/data

    networks:
      - proxy_network
      - identity_backend
      - database_network

    healthcheck:
      test:
        - CMD
        - /app/lldap
        - healthcheck
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 30s

volumes:
  lldap_data:

networks:
  proxy_network:
    external: true
  identity_backend:
    driver: bridge
    internal: true
  database_network:
    external: true
```

Notice there is no `ports:` block at all. Nginx Proxy Manager reaches port `17170` over `proxy_network`, and Authelia reaches port `3890` over `identity_backend`, so the host firewall doesn't need any extra open ports. Defining the built-in `/app/lldap healthcheck` also lets Authelia wait cleanly with `depends_on: condition: service_healthy` during stack restarts.

### Generating cryptographic secrets

`LLDAP_JWT_SECRET` signs web UI session tokens, while `LLDAP_KEY_SEED` derives the encryption key used for sensitive fields stored in PostgreSQL. Generate two distinct 32-byte random hex strings with OpenSSL and store them in `.env`:

```bash
openssl rand -hex 32 # LLDAP_JWT_SECRET
openssl rand -hex 32 # LLDAP_KEY_SEED
```

> Back up `LLDAP_KEY_SEED` in a password manager and never rotate it casually. LLDAP derives the database encryption key from this seed; changing or losing it prevents LLDAP from decrypting stored credentials and secrets in PostgreSQL.
{: .prompt-warning }

---

## Modeling users and RBAC groups

After starting LLDAP and proxying `https://id.namju.kim` to `lldap:17170` in Nginx Proxy Manager, sign in with the bootstrap `admin` account. Define a small set of role-based groups up front so Authelia access rules and OIDC apps like Gitea and Outline can reference the same group names everywhere.

### Standard group hierarchy

| Group (`cn`) | Purpose & Scope | Example Services |
| :--- | :--- | :--- |
| `admin` | Full infrastructure control | Portainer, Uptime Kuma, Nginx Proxy Manager |
| `developer` | Source code and CI/CD access | Gitea, Gitea Actions Runner |
| `guest` | Read-only or shared knowledge base access | Outline Wiki |

```mermaid
flowchart TD
    U_Namju["uid=namju"] --> G_Admin["cn=admin"]
    U_Namju --> G_Dev["cn=developer"]
    U_Namju --> G_Guest["cn=guest"]
    U_Guest["uid=family_guest"] --> G_Guest
```

In the LLDAP web UI:

1. **Groups tab**: Create `admin`, `developer`, and `guest`.
2. **Users tab**: Create your primary account (`namju`) with email, display name, and password, then add it to all three groups.
3. **Least-privilege guest accounts**: Create separate accounts for family members or collaborators and assign only `guest` so they never reach infrastructure portals.

One more step worth doing right away is creating a **dedicated read-only bind account** for SSO. Handing the full `admin` password to Authelia means a leaked config file could modify users and groups across your entire directory. Create a service account such as `authelia_bind` and place it solely in LLDAP's built-in **`lldap_strict_readonly`** group—it can verify user logins and query group memberships without holding any write privileges.

---

## Verifying health and LDAP queries

Start the container and confirm its built-in healthcheck reports `healthy`:

```bash
# Start LLDAP
docker compose up -d lldap

# Check container health status
docker inspect --format='{% raw %}{{json .State.Health.Status}}{% endraw %}' lldap
# Expected output: "healthy"
```

Next, verify that LDAP v3 queries succeed from inside the isolated `identity_backend` network by attaching a temporary `ldapsearch` container:

```bash
docker run --rm --network identity_backend osixia/openldap:latest \
  ldapsearch -x -H ldap://lldap:3890 \
  -b "dc=namju,dc=kim" \
  -D "uid=admin,ou=people,dc=namju,dc=kim" \
  -w "your_admin_password" \
  "(uid=namju)"
```

Here `-b` sets the search Base DN, `-D` specifies the full bind DN, and `"(uid=namju)"` filters for the target user. If the output returns the user's DN (`uid=namju,ou=people,dc=namju,dc=kim`) along with their `memberOf` group entries, LLDAP is ready to serve downstream authentication requests.

If `ldapsearch` fails with `Can't contact LDAP server`, check that the temporary container attached to `--network identity_backend` and that the hostname matches the `lldap` container name. If it returns `Invalid credentials (49)`, double-check that the bind DN includes `ou=people` and that the password matches the value in `.env`.

---

## Production caveats and checklist

LLDAP itself stays low-maintenance once deployed, but two security boundaries deserve explicit attention before rolling it out across your stack.

> **Plaintext LDAP scope and bind account privileges**: Running plain `ldap://lldap:3890` is acceptable only inside an `internal: true` Docker bridge on a single host. If another physical machine on your LAN ever needs to query LLDAP directly, enable LDAPS (`LLDAP_LDAPS_OPTIONS__ENABLED=true`) with valid TLS certificates. In production, also switch Authelia from the bootstrap `admin` bind DN to a dedicated service account in `lldap_strict_readonly`.
{: .prompt-warning }

Before connecting downstream apps, run through this checklist:

- [ ] `LLDAP_KEY_SEED` and `LLDAP_JWT_SECRET` generated with `openssl rand -hex 32` and backed up safely
- [ ] Port `3890` left unpublished on the host, with the other containers on LLDAP's networks reviewed
- [ ] Dedicated `lldap` PostgreSQL database connected and `/app/lldap healthcheck` returning `healthy`
- [ ] RBAC groups (`admin`, `developer`, `guest`) and a `lldap_strict_readonly` bind account verified via `ldapsearch`

With LLDAP acting as the central user directory, the next step is putting an SSO portal in front of every web app—see [setting up SSO and Forward Auth with Authelia and Nginx Proxy Manager](/en/posts/authelia-nginx-proxy-manager-sso-forward-auth/).

{% linkpreview "https://github.com/lldap/lldap" %}
