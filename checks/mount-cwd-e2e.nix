{
  mkLaunch,
  mkSandbox,
  pkgs,
  ...
}:
let
  mkCheck =
    {
      backend,
      storeDisk ? true,
    }:
    let
      vm = mkSandbox {
        inherit backend;
        quiet = false;
        machine = {
          memory = 768;
          vcpu = 1;
        };
        persistence = {
          homeSize = 256;
          storeOverlay = "overlay.img";
          storeOverlaySize = 512;
          inherit storeDisk;
        };
        workspace = {
          enable = true;
          addCurrentDir = true;
          spaces.extra = "extra";
        };
        writeFiles = {
          "/etc/agentspace-inline" = {
            text = "injected";
            chown = "agent:users";
            mode = "0640";
          };
          "/home/agent/roundtrip" = {
            path = "roundtrip";
            chown = "agent:users";
            writeBack = true;
          };
        };
        run = [
          {
            exec = [
              "${pkgs.runtimeShell}"
              "-ec"
              ''
                printf '%s\n' "$1" > helper-cid
                test -p helper-wait || ${pkgs.coreutils}/bin/mkfifo helper-wait
                exec ${pkgs.coreutils}/bin/cat helper-wait
              ''
              "agentspace-check-helper"
              "{{.CID}}"
            ];
          }
        ];
        extraModules = [
          (
            { lib, pkgs, ... }:
            {
              # virtiofsd's default namespace sandbox cannot finish its mount
              # setup inside the unprivileged Nix build sandbox — it dies with
              # "Error entering sandbox: CleanMount(... PermissionDenied)" — and
              # its only other mode (chroot) requires root. The build sandbox
              # already isolates this test; run virtiofsd without its own sandbox.
              agentspace.sandbox.virtiofsd.extraArgs = [
                "--sandbox"
                "none"
              ];
              # The Nix build sandbox filters POSIX ACL xattr calls with
              # EOPNOTSUPP. Disable ACL negotiation in this test so guest
              # path traversal uses ordinary mode bits; production shares
              # retain their ACL support.
              # The sandbox also bind-mounts each store input separately.
              # Hide those mount boundaries from the guest's overlay lower
              # directory: overlayfs rejects virtiofs automount dentries
              # with EREMOTE, unlike an ordinary host store.
              agentspace.sandbox.virtiofsd.package = pkgs.writeShellScriptBin "virtiofsd" ''
                args=()
                for arg in "$@"; do
                  case "$arg" in
                    --posix-acl) ;;
                    --shared-dir=/nix/store) args+=("$arg" --no-announce-submounts) ;;
                    *) args+=("$arg") ;;
                  esac
                done
                exec ${pkgs.virtiofsd}/bin/virtiofsd "''${args[@]}"
              '';
              environment.systemPackages = lib.mkForce [
                pkgs.bashInteractive
                pkgs.coreutils
                pkgs.systemd
                pkgs.util-linux
              ];
              # SSH and guest control use vsock, so this workload also covers
              # operation without a configured network interface.
              microvm.interfaces = lib.mkForce [ ];
            }
          )
        ];
      };
      launchScript = mkLaunch vm;
      nix = "${vm.config.nix.package}/bin/nix";
      checkName = "sandbox-${backend}${pkgs.lib.optionalString (!storeDisk) "-shared-store"}-real-boot";
    in
    pkgs.runCommand checkName
      {
        nativeBuildInputs = [ pkgs.coreutils ];
        requiredSystemFeatures = [ "kvm" ];
      }
      ''
        set -euo pipefail

        if [ ! -r /dev/kvm ] || [ ! -w /dev/kvm ]; then
          echo "${checkName}: readable and writable /dev/kvm is required" >&2
          exit 1
        fi

        ${pkgs.lib.optionalString (backend == "qemu") ''
          if [ ! -r /dev/vhost-vsock ] || [ ! -w /dev/vhost-vsock ]; then
            echo "${checkName}: readable and writable /dev/vhost-vsock is required for virtle's QEMU vsock transport" >&2
            exit 1
          fi
        ''}

        workspace_root="''${WORKSPACE:-}"
        if [ -z "$workspace_root" ]; then
          workspace_root="''${TMPDIR:-$PWD}"
        fi
        test_root=$(mktemp -d "$workspace_root/.mc.XXXXXX")
        project_dir="$test_root/p"

        export HOME="$test_root/home"
        export XDG_RUNTIME_DIR="$test_root/runtime"
        # Surface managed-process (virtiofsd and VMM) output in the build log;
        # virtle discards it below debug verbosity.
        export AGENTSPACE_LAUNCH_VERBOSITY=-vv

        cleanup() {
          status=$?
          rm -r -- "$test_root"
          exit "$status"
        }
        trap cleanup EXIT

        mkdir -p "$HOME" "$XDG_RUNTIME_DIR" "$project_dir/extra"
        chmod 700 "$XDG_RUNTIME_DIR"
        printf '%s\n' mounted > "$project_dir/sentinel"
        printf '%s\n' extra > "$project_dir/extra/sentinel"
        printf '%s\n' from-host > "$project_dir/roundtrip"
        cd "$project_dir"

        timeout --kill-after=15s 90s ${launchScript} \
          /bin/sh -c '
            set -eu
            test "$(cat /etc/agentspace-inline)" = injected
            test "$(stat -c %a /etc/agentspace-inline)" = 640
            test "$(stat -c %U /etc/agentspace-inline)" = agent
            test "$(cat /home/agent/roundtrip)" = from-host
            test "$(cat "$WORKSPACE/p/sentinel")" = mounted
            test "$(cat "$WORKSPACE/extra/sentinel")" = extra
            printf "%s\n" guest-write > "$WORKSPACE/p/guest-write"
            printf "%s\n" from-guest > /home/agent/roundtrip
            printf "%s\n" persistent > /home/agent/persistent
            export NIX_REMOTE=daemon
            printf "%s\n" agentspace-store-canary > /home/agent/store-canary
            ${nix} store add-file /home/agent/store-canary > /home/agent/store-canary.path
            canary_path=$(cat /home/agent/store-canary.path)
            test -e "/nix/.rw-store/store/''${canary_path##*/}"
            ${nix} path-info "$canary_path"
            sync
          ' 2>&1 | tr -d '\r'

        test "$(cat guest-write)" = guest-write
        test "$(cat roundtrip)" = from-guest
        test "$(cat helper-cid)" -gt 2
        rm helper-cid

        # A fresh boot reuses the same home and writable store images.
        timeout --kill-after=15s 90s ${launchScript} \
          /bin/sh -c '
            set -eu
            test "$(cat /home/agent/persistent)" = persistent
            test "$(cat /home/agent/roundtrip)" = from-guest
            test -S /nix/var/nix/daemon-socket/socket
            export NIX_REMOTE=daemon
            canary_path=$(cat /home/agent/store-canary.path)
            ${nix} path-info "$canary_path"
            test "$(cat "$canary_path")" = agentspace-store-canary
            test -e "/nix/.rw-store/store/''${canary_path##*/}"
          ' 2>&1 | tr -d '\r'

        test "$(cat helper-cid)" -gt 2
        echo "${checkName}: passed"
        touch "$out"
      '';
in
{
  mount-cwd-real-boot = mkCheck { backend = "qemu"; };
  qemu-shared-store-real-boot = mkCheck {
    backend = "qemu";
    storeDisk = false;
  };
  cloud-hypervisor-real-boot = mkCheck { backend = "cloud-hypervisor"; };
  cloud-hypervisor-shared-store-real-boot = mkCheck {
    backend = "cloud-hypervisor";
    storeDisk = false;
  };
}
