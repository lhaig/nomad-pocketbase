# nomad-pocketbase

A Nomad job for a single [PocketBase](https://pocketbase.io/) instance, deployed with [Ramble](https://ramble.openwander.org/), the Nomad CLI or the [Wander](https://github.com/open-wander/wander) CLI. The job file parses under both Nomad and Wander.

PocketBase is a backend in one binary: an embedded SQLite database, authentication, file storage, realtime subscriptions and an admin dashboard. It is open source under the MIT License.

## Overview

PocketBase publishes no official container image. The job downloads the release zip from GitHub with an `artifact` block, checks it against a SHA-256 checksum and runs the binary in a pinned Alpine image (`alpine:3.25.1`). The default version is `0.40.6`.

The task serves the REST API and the admin dashboard (`/_/`) on port 8090. A start script runs `pocketbase serve` with these directories on one volume mounted at `/pb`:

| Directory | Contents |
|-----------|----------|
| `/pb/pb_data` | SQLite databases and uploaded files |
| `/pb/pb_migrations` | Your migration files (optional) |
| `/pb/pb_hooks` | Your JavaScript hooks (optional) |
| `/pb/pb_public` | Static files served at `/` (optional) |

PocketBase keeps its data in SQLite, which allows one writer. The job runs one instance and must not be scaled.

## Prerequisites

1. Nomad clients on Linux with the Docker driver and the CNI plugins installed. Bridge networking requires the CNI plugins. The clients need outbound access to `github.com` to download the release.

2. Secrets in a [Nomad Variable](https://developer.hashicorp.com/nomad/docs/concepts/variables). The encryption key encrypts the settings PocketBase stores, such as SMTP and S3 credentials. It must be exactly 32 characters, and PocketBase refuses to start with any other length:

```bash
nomad var put nomad/jobs/pocketbase \
  encryption_key="$(openssl rand -hex 16)"
```

The job fails to start when `encryption_key` is missing. Keep the key. PocketBase cannot read its encrypted settings without it.

3. Storage for `/pb`. The task runs as uid 1000 by default (see `user`). Choose one approach:

   **Docker bind mount** (default):
   ```bash
   mkdir -p /opt/pocketbase
   chown 1000:1000 /opt/pocketbase
   ```

   Bind mounts need volumes enabled in the Docker plugin of the Nomad client config:

   ```hcl
   plugin "docker" {
     config {
       volumes {
         enabled = true
       }
     }
   }
   ```

   Warning: a bind mount is a directory on one client. If the allocation is rescheduled to another client, PocketBase starts with an empty data directory. Set `bind_node` to the name of the client that holds the directory to pin the allocation to it. For production, use a host volume or a CSI volume.

   **Nomad host volume**: configure a [host volume](https://developer.hashicorp.com/nomad/docs/configuration/client#host_volume-block) named `pocketbase-data` in the client config. The directory must be owned by the task user.

   **CSI volume**: register a CSI volume named `pocketbase-data` before deploying.

## Usage

With Ramble:

```bash
ramble job run lhaig/nomad-pocketbase
```

With the Nomad CLI:

```bash
nomad job run nomad-pocketbase.nomad.hcl
```

### First superuser

There are two ways to create the first superuser.

**From the Nomad Variable.** Add `admin_email` and `admin_password` to the variable. On every start, the job creates that superuser or resets its password to the value in the variable. Include all keys in one command, because `nomad var put` replaces the whole variable:

```bash
nomad var put nomad/jobs/pocketbase \
  encryption_key="..." \
  admin_email="admin@example.com" \
  admin_password="..."
```

The password is passed to `pocketbase superuser upsert` as a command argument, so it is visible in the process list of the client for the second the command runs. It is removed from the environment before the server starts. A password changed in the dashboard is reset on the next start while `admin_password` is set. Remove both keys once the superuser exists if you prefer to manage it in the dashboard.

**From the install link.** Without `admin_email` and `admin_password`, PocketBase writes a one-time install link to the task log on first start:

```bash
nomad alloc logs -job pocketbase
```

Replace `0.0.0.0:8090` in the link with the address of the job and open it to create the superuser.

### With Traefik

```bash
nomad job run \
  -var="traefik_host=pb.example.com" \
  nomad-pocketbase.nomad.hcl
```

When `traefik_host` is set, the job adds Traefik tags that route `https://<traefik_host>` to PocketBase. The dashboard is then at `https://<traefik_host>/_/`.

### On arm64 clients

The release zip is built per architecture. Set `arch` to the architecture of the client nodes. The job adds a constraint on `attr.cpu.arch`, so the allocation only runs on matching nodes:

```bash
nomad job run \
  -var="arch=arm64" \
  nomad-pocketbase.nomad.hcl
```

### Additional serve arguments

`extra_args` appends arguments to `pocketbase serve`, for example to restrict CORS origins:

```bash
nomad job run \
  -var='extra_args=["--origins=https://app.example.com"]' \
  nomad-pocketbase.nomad.hcl
```

## Variables

| Name | Description | Default |
|------|-------------|---------|
| `datacenters` | List of datacenters to deploy to | `["dc1"]` |
| `pocketbase_version` | PocketBase release version, without the leading `v` | `0.40.6` |
| `pocketbase_checksums` | SHA-256 checksums of the release zips by architecture | checksums for `0.40.6` |
| `arch` | Client architecture: `amd64` or `arm64` | `amd64` |
| `base_image` | Image the binary runs in | `alpine:3.25.1` |
| `user` | User and group the task runs as | `1000:1000` |
| `port` | Host port (0 for dynamic) | `0` |
| `cpu` | CPU in MHz | `200` |
| `memory` | Memory in MB | `256` |
| `extra_args` | Additional arguments for `pocketbase serve` | `[]` |
| `traefik_host` | Hostname for Traefik routing. Empty disables Traefik tags | `""` |
| `traefik_entrypoint` | Traefik entrypoint | `https` |
| `volume_type` | `bind`, `host` or `csi` | `bind` |
| `host_data_path` | Host path mounted at `/pb` (bind mode) | `/opt/pocketbase` |
| `bind_node` | Node name to pin the allocation to (bind mode only) | `""` |
| `volume_source` | Nomad volume name (host and csi modes) | `pocketbase-data` |
| `csi_access_mode` | CSI access mode | `single-node-writer` |
| `csi_attachment_mode` | CSI attachment mode | `file-system` |
| `nomad_var_path` | Nomad Variable path for secrets | `nomad/jobs/pocketbase` |
| `service_provider` | Service discovery provider (`nomad` or `consul`) | `nomad` |

### Nomad Variable keys

| Key | Required | Description |
|-----|----------|-------------|
| `encryption_key` | yes | Settings encryption key, exactly 32 characters |
| `admin_email` | no | Superuser created or updated on every start, together with `admin_password` |
| `admin_password` | no | Password of that superuser |

## Health and shutdown

The service check calls `GET /api/health` on port 8090. The group sets `shutdown_delay` to 10 seconds so Traefik removes the allocation before PocketBase stops.

## Upgrading PocketBase

PocketBase applies its migrations forward on start. For this reason the job sets `auto_revert = false`, and a failed deployment is not rolled back to the previous version.

To upgrade:

1. Back up `/pb/pb_data`. PocketBase also offers backups in the dashboard under Settings, Backups.
2. Read the release notes on the [releases page](https://github.com/pocketbase/pocketbase/releases). PocketBase is not yet at version 1.0, and minor versions can contain breaking changes.
3. Set `pocketbase_version` to the new version and `pocketbase_checksums` to the `linux_amd64` and `linux_arm64` lines from the release's `checksums.txt`. The download fails when a checksum does not match.

```bash
nomad job run \
  -var="pocketbase_version=X.Y.Z" \
  -var='pocketbase_checksums={"amd64":"...","arm64":"..."}' \
  nomad-pocketbase.nomad.hcl
```

## Tests

```bash
./tests/validate.sh
```

The script runs `nomad fmt -check`, and `nomad job validate` and `wander job validate` against the default variables and several variants. It then renders each variant with `nomad job run -output` and checks the result with grep. No Nomad agent is required. The script expects the `wander` binary in `PATH` or in `$HOME/go/bin`.

## License

MPL-2.0. This applies to the files in this repository, not to PocketBase.
