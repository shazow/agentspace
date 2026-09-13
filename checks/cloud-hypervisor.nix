{
  mkSandbox,
  pkgs,
  virtlePackage,
  ...
}:
let
  sandbox = mkSandbox {
    backend = "cloud-hypervisor";
    # XXX: Exercise the default NIC after Cloud Hypervisor networking is wired.
    extraModules = [ ({ lib, ... }: { microvm.interfaces = lib.mkForce [ ]; }) ];
    machine = {
      memory = 512;
      vcpu = 1;
    };
    workspace.spaces = {
      project = "/work/project";
      "nested/project" = "/work/nested";
    };
    writeFiles."/etc/agentspace-check" = {
      text = "provisioned";
      mode = "0640";
      chown = "agent:users";
    };
    volumes = [
      {
        image = "/images/data.qcow2";
        imageType = "qcow2";
        mountPoint = "/mnt/data";
        size = 256;
        autoCreate = false;
        readOnly = true;
      }
    ];
    run = [ { exec = [ "true" ]; } ];
  };
  config = sandbox.config;
  manifest = config.agentspace.sandbox.launch.virtleManifestData;
  # Validation only reads manifest fields. Keep their rendered paths without
  # building the guest closure, which the real-boot check exercises separately.
  manifestFile = (pkgs.formats.toml { }).generate "cloud-hypervisor-manifest.toml" (
    builtins.fromJSON (builtins.unsafeDiscardStringContext (builtins.toJSON manifest))
  );
  qga = config.systemd.services.qemu-guest-agent;
  shares = builtins.filter (mount: mount.type == "virtiofs") manifest.mounts;
  images = builtins.filter (mount: mount.type == "image") manifest.mounts;

  checked =
    assert manifest.backend == "cloud-hypervisor";
    assert manifest.machine.memory == 512 && manifest.machine.vcpu == 1;
    assert manifest.ssh.autoprovision;
    assert manifest.ssh.user == "agent";
    assert manifest.vsock.enabled;
    assert pkgs.lib.hasInfix "--path=4294967295:${toString manifest.cloud-hypervisor.guest_agent_port}"
      qga.serviceConfig.ExecStart;
    assert builtins.elem "sshd.service" qga.after;
    assert builtins.elem "sshd.service" qga.requires;
    assert builtins.elem "multi-user.target" qga.wantedBy;
    assert builtins.elem "vmw_vsock_virtio_transport" config.boot.kernelModules;
    assert manifest.workspace.mount_cwd;
    assert builtins.any (share: share.tag == "ro-store" && share.read_only) shares;
    assert builtins.any (share: share.tag == "workspace_cwd" && share.source == ".") shares;
    assert builtins.any (
      share: share.tag == "workspace-project" && share.source == "/work/project"
    ) shares;
    assert builtins.any (image: image.source == ".agentspace/home.img" && image.image.create) images;
    assert builtins.any (
      image:
      image.source == ".agentspace/nix-store-overlay-v2.img"
      && image.image.create
      && image.image.format == "raw"
    ) images;
    assert builtins.any (
      image:
      image.source == "/images/data.qcow2"
      && image.image.format == "qcow2"
      && !image.image.create
      && image.read_only
    ) images;
    assert
      builtins.head manifest.write_files == {
        guest_path = "/etc/agentspace-check";
        text = "provisioned";
        mode = "0640";
        chown = "agent:users";
        follow_links = true;
        write_back = false;
        overwrite = false;
      };
    assert (builtins.head manifest.run).exec == [ "true" ];
    true;
in
{
  cloud-hypervisor-manifest =
    assert checked;
    pkgs.runCommand "cloud-hypervisor-manifest" { } ''
      ${virtlePackage}/bin/virtle \
        --manifest=${manifestFile} \
        manifest validate
      touch "$out"
    '';
}
