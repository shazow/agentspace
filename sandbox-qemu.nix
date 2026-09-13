{
  config,
  lib,
  options,
  pkgs,
  mkExecSSH ? import ./lib/mkExecSSH.nix { inherit pkgs lib; },
  mkVirtioFSD ? import ./lib/mkVirtioFSD.nix { inherit pkgs lib; },
  ...
}:

let
  cfg = config.agentspace.sandbox;
  isQEMU = cfg.backend == "qemu";
  guestAgentPort = 10789;
  persistenceBaseDir = cfg.persistence.baseDir;
  persistenceStateDir = persistenceBaseDir;
  resolvePersistencePath =
    path: if path == null || lib.hasPrefix "/" path then path else "${persistenceBaseDir}/${path}";
  resolvedHomeImage = resolvePersistencePath cfg.persistence.homeImage;
  resolvedStoreOverlay = resolvePersistencePath cfg.persistence.storeOverlay;
  legacyStoreOverlay = resolvePersistencePath "nix-store-overlay.img";
  resolvedSerialMode = if cfg.quiet then "off" else "print";
  workspaceHostDir = cfg.workspace.hostDir;
  workspaceSwapFile = "${cfg.workspace.guestDir}/swapfile";
  workspaceBaseShare = {
    proto = "virtiofs";
    tag = "workspace";
    source = workspaceHostDir;
    mountPoint = cfg.workspace.guestDir;
    securityModel = "mapped";
  };
  workspaceKeyToTag = key: "workspace-${lib.replaceStrings [ "/" "." " " ] [ "-" "-" "-" ] key}";
  workspaceSpaces = lib.optionalAttrs cfg.workspace.enable cfg.workspace.spaces;
  workspaceShares = lib.mapAttrsToList (key: source: {
    proto = "virtiofs";
    tag = workspaceKeyToTag key;
    inherit source;
    mountPoint = "${cfg.workspace.guestDir}/${key}";
    securityModel = "mapped";
  }) workspaceSpaces;
in
{
  imports = [
    ./local-overlay-store.nix
    ./unsupported.nix
  ];

  options.agentspace.sandbox = {
    enable = lib.mkEnableOption "Agent Sandbox MicroVM Environment";

    backend = lib.mkOption {
      type = lib.types.enum [
        "qemu"
        "cloud-hypervisor"
      ];
      default = "qemu";
      description = "Virtual machine backend used by virtle. Cloud Hypervisor requires Linux and KVM.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "agent";
      description = "Username for the guest.";
    };

    groups = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "wheel"
        "kvm"
      ];
      description = "Extra groups for the guest user.";
    };

    hostName = lib.mkOption {
      type = lib.types.str;
      default = "agent-sandbox";
      description = "Hostname for the guest VM.";
    };

    quiet = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Quiet kernel output. Disable to debug boot issues.";
    };

    machine = {
      memory = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4 * 1024;
        description = "Memory size for the guest VM in MiB.";
      };

      vcpu = lib.mkOption {
        type = lib.types.nullOr lib.types.ints.positive;
        default = null;
        description = "Number of vCPUs for the guest VM. Null lets virtle use the host-visible CPU count at launch time.";
      };
    };

    ssh = {
      authorizedKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Setup ssh access with these authorized keys.";
      };

      command = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Default remote shell command passed to the sandbox SSH session.";
      };

      exec = lib.mkOption {
        type = lib.types.nullOr (lib.types.listOf lib.types.str);
        default = null;
        example = [
          "/usr/bin/ssh"
          "-F"
          "ssh_config"
        ];
        description = ''
          Complete host-side SSH argv used by virtle. When unset, agentspace
          generates a default OpenSSH command. Use `lib.mkExecSSH` to build the
          common OpenSSH argv with optional config and identity arguments.
        '';
      };

      autoconnect = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Whether the generated launch wrapper should attach an SSH session automatically.";
      };

    };

    persistence = {
      baseDir = lib.mkOption {
        type = lib.types.str;
        default = ".agentspace";
        description = "Base directory for generated sandbox persistence paths.";
      };

      # TODO: Remove this after 2026-06-01
      basedir = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        visible = false;
        description = "Deprecated spelling of baseDir.";
      };

      homeImage = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = "home.img";
        description = "Path to the ext4 disk image for home directory persistence. Set to null to disable.";
      };

      homeSize = lib.mkOption {
        type = lib.types.ints.positive;
        default = 4096;
        description = "Size of persistent home image in MB.";
      };

      storeOverlay = lib.mkOption {
        type = lib.types.str;
        default = "nix-store-overlay-v2.img";
        description = "Path for the writable nix store overlay image.";
      };

      storeOverlaySize = lib.mkOption {
        type = lib.types.ints.positive;
        default = 8192;
        description = "Size in MiB used when creating the writable Nix store overlay image. Existing images are not resized.";
      };

      storeDisk = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Whether to boot from a generated read-only Nix store disk instead of a host store share.";
      };
    };

    workspace = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Enable workspace-oriented host directory mounts.";
      };

      guestDir = lib.mkOption {
        type = lib.types.str;
        default = "/home/${cfg.user}/workspace";
        description = "Guest directory containing workspace spaces and exported as WORKSPACE.";
      };

      hostDir = lib.mkOption {
        type = lib.types.str;
        default = "${persistenceStateDir}/workspace";
        description = "Host directory backing the default workspace share.";
      };

      addCurrentDir = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = "Include the launch-time $PWD as a workspace";
      };

      spaces = lib.mkOption {
        type = lib.types.attrsOf lib.types.str;
        default = { };
        example = {
          agentspace = "/home/example/projects/agentspace";
          "project2/foo" = "/home/example/foo";
        };
        description = "Host directories to mount";
      };
    };

    shares = lib.mkOption {
      type = options.microvm.shares.type;
      default = [ ];
      description = "Additional host directory shares mounted in the sandbox, using the microvm.shares schema.";
    };

    volumes = lib.mkOption {
      type = options.microvm.volumes.type;
      default = [ ];
      description = "Additional disk images attached to the sandbox, using the microvm.volumes schema.";
    };

    forwardPorts = lib.mkOption {
      type = options.microvm.forwardPorts.type;
      default = [ ];
      description = "Additional user-network port forwards for the sandbox, using the microvm.forwardPorts schema.";
    };

    run = lib.mkOption {
      type = lib.types.listOf (
        lib.types.submodule (
          { ... }:
          {
            options = {
              exec = lib.mkOption {
                type = lib.types.nonEmptyListOf lib.types.str;
                example = [
                  "xdg-dbus-proxy"
                  "{{.Env.DBUS_SESSION_BUS_ADDRESS}}"
                  "{{.Workspace.HostPath}}/dbus-proxy.sock"
                  "--filter"
                ];
                description = "Host-side argv run and managed by virtle. Template variables include Workspace.GuestPath, Workspace.HostPath, CID, StateDir, vars entries, and Env.";
              };

              vars = lib.mkOption {
                type = lib.types.attrsOf lib.types.anything;
                default = { };
                description = "Additional template variables exposed to this run command.";
              };
            };
          }
        )
      );
      default = [ ];
      description = "Host-side commands managed for the lifetime of the virtle launch.";
    };

    swapSize = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 0;
      description = "Size of the guest sparse swapfile in MiB. Set to 0 to disable (e.g. 4096).";
    };

    balloon = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Enable the virtio-balloon device and virtle's default runtime balloon controller.";
    };

    notifications = {
      command = lib.mkOption {
        type = lib.types.str;
        default = "";
        example = ''
          notify-send "virtle: $VIRTLE_NOTIFY_STATE - $VIRTLE_NOTIFY_MESSAGE"
        '';
        description = "Host-side shell command for virtle runtime notification hooks. Set to an empty string to disable notifications.";
      };

      states = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "Optional notification state allowlist. Empty means all states.";
      };
    };

    writeFiles = lib.mkOption {
      type = lib.types.attrsOf (
        lib.types.submodule (
          { ... }:
          {
            options = {
              text = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = ''{"foo": "bar"}'';
                description = "Plaintext to write into the guest file. Use path for binary files.";
              };

              chown = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "agent:users";
                description = "Optional user:group ownership value applied after writing the guest file.";
              };

              path = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                description = "Host path whose bytes are written into the guest file.";
              };

              followLinks = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Whether to follow symlinks when reading the host path.";
              };

              writeBack = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether to write guest file contents back to the host path on shutdown or suspend.";
              };

              mode = lib.mkOption {
                type = lib.types.nullOr lib.types.str;
                default = null;
                example = "0644";
                description = "Optional four-digit octal permission mode applied after writing the guest file.";
              };

              overwrite = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = "Whether to overwrite the guest file when it already exists.";
              };
            };
          }
        )
      );
      default = { };
      description = "Files to write into the guest during fresh VM launch, keyed by absolute guest path.";
    };

    nixStoreShareSocket = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/var/run/virtiofs-nix-store.sock";
      description = ''
        Existing host-side virtiofsd socket for the Nix store share. If
        provided, the VM uses this socket instead of having virtle start a
        userland virtiofsd process for the share.
      '';
    };

    virtiofsd = mkVirtioFSD.options { inherit options config; };

    homeModules = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [ ];
      description = "Extra Home Manager modules imported for the sandbox user.";
    };

    extraModules = lib.mkOption {
      type = lib.types.listOf lib.types.raw;
      default = [ ];
      description = "Extra modules imported for NixOS.";
    };

    launch = {
      commonInit = lib.mkOption {
        type = lib.types.lines;
        readOnly = true;
        internal = true;
      };

      virtleManifestData = lib.mkOption {
        type = lib.types.anything;
        readOnly = true;
        internal = true;
      };

      virtleManifest = lib.mkOption {
        type = lib.types.str;
        readOnly = true;
        internal = true;
      };

      virtleManifestTemplate = lib.mkOption {
        type = lib.types.path;
        readOnly = true;
        internal = true;
      };
    };
  };

  config = lib.mkIf cfg.enable (
    let
      agentspace-logout = pkgs.writeShellScriptBin "agentspace-logout" ''
        set -eu

        uptime_seconds="$(cut -d. -f1 /proc/uptime)"
        if [ "$uptime_seconds" -gt 0 ] && fd --type f --hidden --follow --changed-within "''${uptime_seconds}s" . "$HOME" | {
          read -r _
        }; then
          printf '%s' "Found files in \$HOME modified since boot. Power off anyway? [N/y] "
          read -r confirm
          case "$confirm" in
            y|Y) ;;
            *) exit 0 ;;
          esac
        fi

        exec sudo poweroff
      '';

      initDirs = lib.unique (builtins.map (volume: builtins.dirOf volume.image) config.microvm.volumes);

      commonInit = ''
        echo "🚀 Preparing Agent ${cfg.backend} Sandbox..."
      ''
      + lib.optionalString (resolvedStoreOverlay != legacyStoreOverlay) ''
        if [ -e ${lib.escapeShellArg legacyStoreOverlay} ]; then
          ${pkgs.coreutils}/bin/printf '%s\n' ${lib.escapeShellArg "agentspace: legacy Nix store overlay ${legacyStoreOverlay} is no longer used and can be safely deleted."} >&2
        fi
      ''
      + lib.optionalString cfg.workspace.enable ''
        ${pkgs.coreutils}/bin/mkdir -p ${lib.escapeShellArg workspaceHostDir}
      ''
      + lib.optionalString nixStoreShareUsesSocket ''
        if [ ! -S ${lib.escapeShellArg cfg.nixStoreShareSocket} ]; then
          echo "agentspace: nixStoreShareSocket does not exist or is not a socket: ${lib.escapeShellArg cfg.nixStoreShareSocket}" >&2
          exit 1
        fi
      ''
      + lib.optionalString (cfg.workspace.enable && cfg.workspace.addCurrentDir) ''
        echo "📂 Mounting current directory into workspace"
        cd "$REPO_DIR"
      '';

      sshAutoprovision = cfg.ssh.exec == null && cfg.ssh.authorizedKeys == [ ];
      defaultSSHExec = mkExecSSH { };
      sshExec = if cfg.ssh.exec != null then cfg.ssh.exec else defaultSSHExec;
      nixStoreShareUsesSocket = cfg.nixStoreShareSocket != null;
      isNixStoreShare = share: share.tag == "ro-store";
      virtiofsShares = builtins.filter (
        share: share.proto == "virtiofs" && !(cfg.persistence.storeDisk && isNixStoreShare share)
      ) config.microvm.shares;
      ninepShares = builtins.filter (share: share.proto == "9p") config.microvm.shares;
      inherit (pkgs.stdenv.hostPlatform) system;
      arch = builtins.head (builtins.split "-" system);
      canSandbox = builtins.elem "--enable-seccomp" (config.microvm.qemu.package.configureFlags or [ ]);

      mkVirtioFSDaemonCommand = mkVirtioFSD {
        inherit (cfg) hostName;
        inherit (config.microvm) hypervisor;
        inherit (cfg.virtiofsd)
          package
          group
          threadPoolSize
          inodeFileHandles
          extraArgs
          ;
      };

      notificationManifest = {
        states = cfg.notifications.states;
      }
      // lib.optionalAttrs (cfg.notifications.command != "") {
        exec = [
          pkgs.runtimeShell
          "-c"
          cfg.notifications.command
        ];
      };

      mkManifestImageMount = volume: {
        type = "image";
        source = volume.image;
        read_only = volume.readOnly;
        image = {
          format = volume.imageType;
          size = volume.size;
          fs = volume.fsType;
          create = volume.autoCreate;
          direct = volume.direct;
        }
        // lib.optionalAttrs (volume.label != null) { label = volume.label; }
        // lib.optionalAttrs (volume.serial != null) { serial = volume.serial; };
      };
      manifestImageMounts =
        lib.optionals cfg.persistence.storeDisk [
          {
            type = "image";
            source = config.microvm.storeDisk;
            read_only = true;
            image = { };
          }
        ]
        ++ builtins.map mkManifestImageMount config.microvm.volumes;

      manifestForwardPorts = builtins.map (
        {
          proto,
          from,
          host,
          guest,
        }:
        {
          inherit proto from;
          host = "${host.address}:${toString host.port}";
          guest = "${guest.address}:${toString guest.port}";
        }
      ) config.microvm.forwardPorts;

      manifestWorkspace = lib.optionalAttrs cfg.workspace.enable (
        {
          guest_dir = cfg.workspace.guestDir;
          host_dir = cfg.workspace.hostDir;
        }
        // lib.optionalAttrs cfg.workspace.addCurrentDir {
          mount_cwd = true;
        }
      );

      runConfigVars = {
        user = cfg.user;
        hostName = cfg.hostName;
        workspace = {
          enable = cfg.workspace.enable;
          guestDir = cfg.workspace.guestDir;
          hostDir = cfg.workspace.hostDir;
          addCurrentDir = cfg.workspace.addCurrentDir;
          spaces = cfg.workspace.spaces;
        };
        persistence = {
          baseDir = cfg.persistence.baseDir;
          homeImage = cfg.persistence.homeImage;
          homeSize = cfg.persistence.homeSize;
          storeOverlay = cfg.persistence.storeOverlay;
          storeOverlaySize = cfg.persistence.storeOverlaySize;
          storeDisk = cfg.persistence.storeDisk;
        };
      };

      manifestRun = builtins.map (run: {
        exec = run.exec;
        vars = run.vars // {
          Config = runConfigVars;
        };
      }) cfg.run;

      manifestMounts =
        builtins.map (
          share:
          let
            socketPath =
              if nixStoreShareUsesSocket && isNixStoreShare share then cfg.nixStoreShareSocket else share.socket;
          in
          {
            type = "virtiofs";
            tag = share.tag;
            source = share.source;
            read_only = share.readOnly;
            virtiofs = (
              {
                socket = socketPath;
              }
              // lib.optionalAttrs (!(nixStoreShareUsesSocket && isNixStoreShare share)) {
                bin = mkVirtioFSDaemonCommand share;
                args = [ ];
              }
            );
          }
        ) virtiofsShares
        ++ builtins.map (share: {
          type = "9p";
          tag = share.tag;
          source = share.source;
          read_only = share.readOnly;
          "9p" = {
            security_model = share.securityModel;
          };
        }) ninepShares
        ++ manifestImageMounts;

      manifestWriteFiles = lib.mapAttrsToList (
        guestPath: file:
        {
          guest_path = guestPath;
          follow_links = file.followLinks;
          write_back = file.writeBack;
        }
        // lib.optionalAttrs (file.chown != null) { chown = file.chown; }
        // lib.optionalAttrs (file.text != null) { text = file.text; }
        // lib.optionalAttrs (file.mode != null) { mode = file.mode; }
        // lib.optionalAttrs (file.overwrite != null) { overwrite = file.overwrite; }
        // lib.optionalAttrs (file.path != null) { source = file.path; }
      ) cfg.writeFiles;

      virtleManifestData = {
        backend = cfg.backend;
        host_name = cfg.hostName;
        working_dir = ".";
        state_dir = persistenceStateDir;
        machine = {
          memory = config.microvm.mem;
        }
        // lib.optionalAttrs isQEMU {
          type = config.microvm.qemu.machine;
          kvm = pkgs.stdenv.hostPlatform.isLinux && config.microvm.cpu == null;
        }
        // lib.optionalAttrs (cfg.machine.vcpu != null) {
          vcpu = cfg.machine.vcpu;
        }
        // lib.optionalAttrs (isQEMU && config.microvm.machineId != null) {
          id = config.microvm.machineId;
        }
        // lib.optionalAttrs (isQEMU && config.microvm.cpu != null) {
          cpu = config.microvm.cpu;
        };
        kernel = {
          path = "${config.microvm.kernel.out}/${config.system.boot.loader.kernelFile}";
          initrd_path = config.microvm.initrdPath;
          params = config.microvm.kernelParams;
          serial = resolvedSerialMode;
        };
        ssh = {
          exec = sshExec;
          user = cfg.user;
          autoprovision = sshAutoprovision;
        }
        // lib.optionalAttrs isQEMU {
          ready_socket = "ready.sock";
        };
        balloon =
          if config.microvm.balloon then
            {
              enabled = true;
              deflate_on_oom = config.microvm.deflateOnOOM;
              free_page_reporting = true;
            }
          else
            {
              enabled = false;
            };
        mounts = manifestMounts;
        workspace = manifestWorkspace;
        # XXX: Wire Cloud Hypervisor's unprivileged network transport before merging.
        networks = builtins.map (interface: {
          id = interface.id;
          type = interface.type;
          mac = interface.mac;
          forward = manifestForwardPorts;
        }) config.microvm.interfaces;
        notifications = notificationManifest;
        write_files = manifestWriteFiles;
        run = manifestRun;
      }
      // lib.optionalAttrs isQEMU {
        qemu = {
          exec = [
            "${config.microvm.qemu.package}/bin/qemu-system-${arch}"
          ]
          ++ config.microvm.qemu.extraArgs;
          fwd_tunnel_exec = [
            "${config.microvm.vmHostPackages.netcat}/bin/nc"
            "{{.Host}}"
            "{{.Port}}"
          ];
          seccomp = canSandbox;
          qmp_socket = if config.microvm.socket != null then config.microvm.socket else "qmp.sock";
          guest_agent_socket = "qga.sock";
        }
        // lib.optionalAttrs (config.microvm.user != null) {
          user = config.microvm.user;
        }
        // lib.optionalAttrs (config.microvm.qemu.machineOpts != null) {
          machine_options = config.microvm.qemu.machineOpts;
        };
        graphics = {
          backend = if config.microvm.graphics.enable then config.microvm.graphics.backend else "headless";
        };
      }
      // lib.optionalAttrs (!isQEMU) {
        cloud-hypervisor = {
          binary = "${config.microvm.cloud-hypervisor.package}/bin/cloud-hypervisor";
          args = config.microvm.cloud-hypervisor.extraArgs;
          guest_agent_port = guestAgentPort;
        };
        vsock.enabled = true;
      };

      tomlFormat = pkgs.formats.toml { };
      virtleManifestTemplate = tomlFormat.generate "virtle-${cfg.hostName}.toml" virtleManifestData;
      virtleManifest = "${persistenceBaseDir}/virtle-${cfg.hostName}.toml";
    in
    lib.mkMerge [
      mkVirtioFSD.moduleDefaults
      {
        assertions = [
          {
            assertion = cfg.persistence.basedir == null;
            message = "agentspace.sandbox.persistence.basedir was renamed to agentspace.sandbox.persistence.baseDir.";
          }
          {
            assertion = cfg.persistence.storeOverlaySize >= 256;
            message = "agentspace.sandbox.persistence.storeOverlaySize must be at least 256 MiB.";
          }
          {
            assertion = cfg.swapSize == 0 || cfg.workspace.enable;
            message = "agentspace.sandbox.swapSize requires agentspace.sandbox.workspace.enable = true because the swapfile is created under WORKSPACE.";
          }
          {
            assertion =
              cfg.nixStoreShareSocket == null
              || (cfg.nixStoreShareSocket != "" && lib.hasPrefix "/" cfg.nixStoreShareSocket);
            message = "agentspace.sandbox.nixStoreShareSocket must be an absolute socket path when set.";
          }
        ];

        agentspace.sandbox.launch = {
          inherit commonInit;
          inherit virtleManifestData;
          inherit virtleManifest;
          inherit virtleManifestTemplate;
        };

        networking.hostName = cfg.hostName;
        networking.nameservers = [
          "1.1.1.1"
          "8.8.8.8"
        ];
        nixpkgs.config.allowUnfree = true;
        services.logrotate.enable = false;
        systemd.services."serial-getty@ttyS0".enable = lib.mkIf (resolvedSerialMode == "print") false;
        systemd.services."serial-getty@ttyAMA0".enable = lib.mkIf (resolvedSerialMode == "print") false;

        # Boot & Kernel
        boot.kernel.sysctl."kernel.unprivileged_userns_clone" = 1;
        boot.kernelParams = lib.mkIf cfg.quiet [
          "quiet"
          "udev.log_level=3"
        ];
        boot.consoleLogLevel = lib.mkIf cfg.quiet 0;
        boot.initrd.verbose = lib.mkIf cfg.quiet false;
        boot.tmp.useTmpfs = false;

        # Need this to fix running out of fd's, but requires root (or CAP_DAC_READ_SEARCH)
        #   agentspace.sandbox.virtiofsd.inodeFileHandles = "mandatory";
        # Workaround during runtime:
        # $ sync && echo 3 > /proc/sys/vm/drop_caches
        # Also:
        boot.kernel.sysctl = {
          # Increase likelihood guest will release inodes, but contingent on memory pressure
          # so unlikely to work in all scenarios.
          "vm.vfs_cache_pressure" = 1000; # Default: 100
        };

        environment.sessionVariables = lib.mkIf cfg.workspace.enable {
          WORKSPACE = cfg.workspace.guestDir;
        };

        # User Configuration
        users.users.${cfg.user} = {
          password = "";
          isNormalUser = true;
          createHome = true;
          home = "/home/${cfg.user}";
          extraGroups = cfg.groups;
          openssh.authorizedKeys.keys = cfg.ssh.authorizedKeys;
        };

        home-manager = {
          useGlobalPkgs = true;
          useUserPackages = true;
          users.${cfg.user} = {
            imports = cfg.homeModules;

            home.username = lib.mkDefault cfg.user;
            home.homeDirectory = lib.mkDefault "/home/${cfg.user}";
            home.stateVersion = lib.mkDefault config.system.stateVersion;

            programs.home-manager.enable = lib.mkDefault true;
          };
        };

        services.openssh = {
          enable = true;
          openFirewall = false;
          settings = {
            PasswordAuthentication = false;
            KbdInteractiveAuthentication = false;
            PermitRootLogin = "no";
          };
        };
        systemd.services.virtle-ssh-signal = lib.mkIf isQEMU {
          wantedBy = [ "multi-user.target" ];
          requires = [ "sshd.service" ];
          after = [ "sshd.service" ];
          serviceConfig.Type = "oneshot";
          script = ''
            ${pkgs.coreutils}/bin/echo SSH-READY > /dev/virtio-ports/virtle.ready
          '';
        };
        services.qemuGuest.enable = true;
        systemd.services.qemu-guest-agent = lib.mkIf (!isQEMU) {
          wantedBy = [ "multi-user.target" ];
          requires = [ "sshd.service" ];
          after = [ "sshd.service" ];
          # Cloud Hypervisor exposes vsock rather than QEMU's virtio-serial
          # channel. CID_ANY keeps the image independent of the runtime CID.
          serviceConfig.ExecStart = lib.mkForce "${config.services.qemuGuest.package}/bin/qemu-ga --statedir /run/qemu-ga --method=vsock-listen --path=4294967295:${toString guestAgentPort}";
        };
        boot.kernelModules = lib.optionals (!isQEMU) [ "vmw_vsock_virtio_transport" ];

        security.sudo.wheelNeedsPassword = false;
        swapDevices = lib.optionals (cfg.swapSize > 0) [
          {
            device = workspaceSwapFile;
            size = cfg.swapSize;
          }
        ];

        # Directory permissions
        systemd.tmpfiles.rules = [
          "d /home/${cfg.user} 0700 ${cfg.user} users -"
        ]
        ++ lib.optionals cfg.workspace.enable [
          "d ${cfg.workspace.guestDir} 0755 ${cfg.user} users -"
        ];

        # Basic Package Set
        environment.systemPackages = [
          agentspace-logout
        ]
        ++ (with pkgs; [
          bashInteractive
          coreutils
          curl
          fd
          git
          gnugrep
          less
          neovim
          which
        ]);

        microvm.binScripts.virtiofsd-run = lib.mkForce ''
          echo "virtiofsd-run is managed by virtle and should not be invoked directly." >&2
          exit 1
        '';

        # MicroVM Configuration
        microvm = {
          storeOnDisk = cfg.persistence.storeDisk;
          mem = cfg.machine.memory;
          vcpu = lib.mkIf (cfg.machine.vcpu != null) cfg.machine.vcpu;
          balloon = lib.mkDefault cfg.balloon;
          socket = if isQEMU then "qmp.sock" else null;
          hypervisor = cfg.backend;

          qemu.serialConsole = lib.mkDefault false;

          interfaces = [
            {
              type = "user";
              id = "microvm1";
              mac = "02:02:00:00:00:01";
            }
          ];

          shares =
            lib.optionals (!cfg.persistence.storeDisk) [
              {
                proto = "virtiofs";
                tag = "ro-store";
                source = "/nix/store";
                mountPoint = "/nix/.ro-store";
                readOnly = true;
              }
            ]
            ++ lib.optionals cfg.workspace.enable [
              workspaceBaseShare
            ]
            ++ lib.optionals (cfg.workspace.enable && cfg.workspace.addCurrentDir) [
              {
                proto = "virtiofs";
                tag = "workspace_cwd";
                source = ".";
                mountPoint = "/mnt/cwd";
                securityModel = "mapped";
              }
            ]
            ++ workspaceShares
            ++ cfg.shares;

          volumes = [
            {
              image = resolvedStoreOverlay;
              mountPoint = "/nix/.rw-store";
              size = cfg.persistence.storeOverlaySize;
            }
          ]
          ++ lib.optionals (cfg.persistence.homeImage != null) [
            {
              image = resolvedHomeImage;
              mountPoint = "/home/${cfg.user}";
              fsType = "ext4";
              size = cfg.persistence.homeSize;
              autoCreate = true;
            }
          ]
          ++ cfg.volumes;

          forwardPorts = cfg.forwardPorts;
        };
      }
    ]
  );
}
