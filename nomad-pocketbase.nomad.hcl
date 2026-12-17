# The "pocketbase" job runs a single PocketBase instance: a backend in one
# binary with an embedded SQLite database, authentication, file storage and
# an admin dashboard.
#
# For more information on PocketBase, refer to:
#
#     https://pocketbase.io/docs
#
# PocketBase publishes no official container image. The job downloads the
# release zip from GitHub, checks it against a SHA-256 checksum and runs the
# binary in a pinned Alpine image.
#
# PocketBase stores its data in SQLite, so it runs as one instance only.
#
# Secrets are read from a Nomad Variable (see nomad_var_path). Required key:
# encryption_key (exactly 32 characters). Optional keys: admin_email and
# admin_password, which create or update a superuser on every start.

variable "datacenters" {
  description = "List of datacenters to deploy to"
  type        = list(string)
  default     = ["dc1"]
}

variable "pocketbase_version" {
  description = "PocketBase release version, without the leading v"
  type        = string
  default     = "0.40.6"
}

variable "pocketbase_checksums" {
  description = "SHA-256 checksums of the linux release zips by architecture, from the release's checksums.txt"
  type        = map(string)
  default = {
    amd64 = "0e1f609158ed945f809f8a02ae012aa0427129c66ebb63c1aee76f2c0309373f"
    arm64 = "d22c66ceb67ca92b7d767f36d826e848a276bcfa3c197ead20bf87c42208984f"
  }
}

variable "arch" {
  description = "CPU architecture of the client nodes to run on (amd64 or arm64)"
  type        = string
  default     = "amd64"

  validation {
    condition     = contains(["amd64", "arm64"], var.arch)
    error_message = "The arch must be amd64 or arm64."
  }
}

variable "base_image" {
  description = "Container image the PocketBase binary runs in"
  type        = string
  default     = "alpine:3.25.1"
}

variable "user" {
  description = "User and group the task runs as"
  type        = string
  default     = "1000:1000"
}

variable "port" {
  description = "Host port to expose PocketBase on (0 for dynamic)"
  type        = number
  default     = 0
}

variable "cpu" {
  description = "CPU allocation in MHz"
  type        = number
  default     = 200
}

variable "memory" {
  description = "Memory allocation in MB"
  type        = number
  default     = 256
}

variable "extra_args" {
  description = "Additional arguments for pocketbase serve, for example --origins=https://app.example.com"
  type        = list(string)
  default     = []
}

variable "traefik_host" {
  description = "Hostname for Traefik routing (empty to disable Traefik tags)"
  type        = string
  default     = ""
}

variable "traefik_entrypoint" {
  description = "Traefik entrypoint to attach the router to"
  type        = string
  default     = "https"
}

variable "volume_type" {
  description = "Storage type for /pb: bind, host or csi"
  type        = string
  default     = "bind"

  validation {
    condition     = contains(["bind", "host", "csi"], var.volume_type)
    error_message = "The volume_type must be bind, host or csi."
  }
}

variable "host_data_path" {
  description = "Host path mounted at /pb (bind mode, must be owned by the task user)"
  type        = string
  default     = "/opt/pocketbase"
}

variable "bind_node" {
  description = "Node name to pin the allocation to (bind mode only). Without it a reschedule starts with empty data"
  type        = string
  default     = ""
}

variable "volume_source" {
  description = "Nomad volume name (host and csi modes)"
  type        = string
  default     = "pocketbase-data"
}

variable "csi_access_mode" {
  description = "CSI access mode (csi mode)"
  type        = string
  default     = "single-node-writer"
}

variable "csi_attachment_mode" {
  description = "CSI attachment mode (csi mode)"
  type        = string
  default     = "file-system"
}

variable "nomad_var_path" {
  description = "Nomad Variable path holding the secrets"
  type        = string
  default     = "nomad/jobs/pocketbase"
}

variable "service_provider" {
  description = "Service discovery provider (nomad or consul)"
  type        = string
  default     = "nomad"
}

locals {
  use_traefik = var.traefik_host != ""
  release_url = "https://github.com/pocketbase/pocketbase/releases/download/v${var.pocketbase_version}/pocketbase_${var.pocketbase_version}_linux_${var.arch}.zip"
  # Flags shared by "serve" and "superuser upsert", so both open the same
  # data directory with the same encryption key.
  pb_flags   = "--dir=/pb/pb_data --encryptionEnv=PB_ENCRYPTION_KEY"
  serve_args = join(" ", concat(["--http=0.0.0.0:8090", "--migrationsDir=/pb/pb_migrations", "--hooksDir=/pb/pb_hooks", "--publicDir=/pb/pb_public"], var.extra_args))
}

job "pocketbase" {
  datacenters = var.datacenters
  type        = "service"

  # For more information and examples on the "update" block, refer to:
  #
  #     https://developer.hashicorp.com/nomad/docs/job-specification/update
  #
  update {
    max_parallel      = 1
    min_healthy_time  = "10s"
    healthy_deadline  = "3m"
    progress_deadline = "10m"
    # PocketBase applies its migrations forward on start, so reverting to the
    # previous version would not roll the data back.
    auto_revert = false
  }

  migrate {
    max_parallel     = 1
    health_check     = "checks"
    min_healthy_time = "10s"
    healthy_deadline = "3m"
  }

  ui {
    description = "PocketBase - Backend in one file"
    link {
      label = "PocketBase documentation"
      url   = "https://pocketbase.io/docs"
    }
  }

  group "pocketbase" {
    count = 1

    # The release zip is downloaded for one architecture, so the allocation
    # must land on a node with that architecture.
    constraint {
      attribute = "$${attr.cpu.arch}"
      value     = var.arch
    }

    # Let Traefik drop the allocation from its routes before the task stops.
    shutdown_delay = "10s"

    restart {
      attempts = 3
      interval = "30m"
      delay    = "15s"
      mode     = "fail"
    }

    # A null static port is rejected by Nomad and Wander, so the static and
    # dynamic forms are two conditional blocks.
    network {
      mode = "bridge"

      dynamic "port" {
        for_each = var.port > 0 ? [1] : []
        labels   = ["http"]

        content {
          static = var.port
          to     = 8090
        }
      }

      dynamic "port" {
        for_each = var.port > 0 ? [] : [1]
        labels   = ["http"]

        content {
          to = 8090
        }
      }
    }

    # Bind mounts live on one node's disk. Pin the allocation to that node so
    # a reschedule never starts PocketBase with an empty data directory.
    dynamic "constraint" {
      for_each = var.volume_type == "bind" && var.bind_node != "" ? [1] : []

      content {
        attribute = "$${node.unique.name}"
        value     = var.bind_node
      }
    }

    # Nomad host and CSI volumes are declared at group level. Bind mode uses
    # a Docker volume on the task instead.
    dynamic "volume" {
      for_each = var.volume_type == "host" ? [1] : []
      labels   = ["pocketbase-data"]

      content {
        type      = "host"
        source    = var.volume_source
        read_only = false
      }
    }

    dynamic "volume" {
      for_each = var.volume_type == "csi" ? [1] : []
      labels   = ["pocketbase-data"]

      content {
        type            = "csi"
        source          = var.volume_source
        read_only       = false
        attachment_mode = var.csi_attachment_mode
        access_mode     = var.csi_access_mode
      }
    }

    # For more information and examples on the "service" block, refer to:
    #
    #     https://developer.hashicorp.com/nomad/docs/job-specification/service
    #
    service {
      name     = "pocketbase"
      port     = "http"
      provider = var.service_provider

      tags = flatten([
        ["pocketbase", "backend"],
        local.use_traefik ? [
          "traefik.enable=true",
          "traefik.http.routers.pocketbase.rule=Host(`${var.traefik_host}`)",
          "traefik.http.routers.pocketbase.entrypoints=${var.traefik_entrypoint}",
          "traefik.http.routers.pocketbase.tls=true",
        ] : [],
      ])

      check {
        name     = "health"
        type     = "http"
        path     = "/api/health"
        interval = "15s"
        timeout  = "5s"

        check_restart {
          limit = 3
          grace = "60s"
        }
      }
    }

    task "pocketbase" {
      driver = "docker"
      user   = var.user

      # The zip holds the pocketbase binary; Nomad unpacks it into local/
      # after the checksum matches.
      artifact {
        source = local.release_url

        options {
          checksum = "sha256:${var.pocketbase_checksums[var.arch]}"
        }
      }

      config {
        image   = var.base_image
        command = "/bin/sh"
        args    = ["/local/start.sh"]
        ports   = ["http"]

        volumes = var.volume_type == "bind" ? ["${var.host_data_path}:/pb"] : []
      }

      dynamic "volume_mount" {
        for_each = var.volume_type == "bind" ? [] : [1]

        content {
          volume      = "pocketbase-data"
          destination = "/pb"
          read_only   = false
        }
      }

      # Start script. With admin_email and admin_password set, it creates or
      # updates that superuser first. The password is removed from the
      # environment before the server starts.
      template {
        data = <<-EOT
#!/bin/sh
set -e
if [ -n "$PB_ADMIN_EMAIL" ] && [ -n "$PB_ADMIN_PASSWORD" ]; then
  /local/pocketbase superuser upsert "$PB_ADMIN_EMAIL" "$PB_ADMIN_PASSWORD" ${local.pb_flags}
fi
unset PB_ADMIN_PASSWORD
exec /local/pocketbase serve ${local.pb_flags} ${local.serve_args}
        EOT

        destination = "local/start.sh"
        perms       = "0755"
      }

      # Required secret. error_on_missing_key fails the render when the key
      # is missing instead of writing <no value>. Values are written with
      # toJSON so characters such as # and quotes survive the env file parser.
      template {
        data = <<-EOT
{{ with nomadVar "${var.nomad_var_path}" }}
PB_ENCRYPTION_KEY={{ .encryption_key | toJSON }}
{{ end }}
        EOT

        destination          = "secrets/pocketbase.env"
        env                  = true
        error_on_missing_key = true
      }

      # Optional secrets in their own template: with error_on_missing_key even
      # "with .missing" would fail. Nomad Variable items are structs, so the
      # guards convert to a string with printf first.
      template {
        data = <<-EOT
{{ with nomadVar "${var.nomad_var_path}" }}
{{ with printf "%s" .admin_email }}PB_ADMIN_EMAIL={{ . | toJSON }}{{ end }}
{{ with printf "%s" .admin_password }}PB_ADMIN_PASSWORD={{ . | toJSON }}{{ end }}
{{ end }}
        EOT

        destination = "secrets/admin.env"
        env         = true
      }

      resources {
        cpu    = var.cpu
        memory = var.memory
      }
    }
  }
}
