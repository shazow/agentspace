# We take over a lot of the VM launching functionality with virtle, so these
# are guardrails to avoid accidentally relying on microvm.nix features which
# aren't propagated up to virtle yet.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  isQEMU = config.agentspace.sandbox.backend == "qemu";
in
{
  config = lib.mkIf config.agentspace.sandbox.enable {
    assertions = [
      {
        assertion = config.microvm.hypervisor == config.agentspace.sandbox.backend;
        message = "Select the virtle backend with agentspace.sandbox.backend, which also configures microvm.hypervisor.";
      }
      {
        assertion = isQEMU || pkgs.stdenv.hostPlatform.isLinux;
        message = "agentspace.sandbox.backend = \"cloud-hypervisor\" requires a Linux host with KVM.";
      }
      {
        assertion = config.microvm.vsock.cid == null;
        message = "Static microvm.vsock.cid is unsupported; virtle configures the vsock transport at launch time.";
      }
      {
        assertion = isQEMU || config.microvm.socket == null;
        message = "Cloud Hypervisor uses a private runtime API socket discoverable through virtle status; custom microvm.socket paths are unsupported.";
      }
      {
        assertion = !config.microvm.registerWithMachined;
        message = "microvm.registerWithMachined is unsupported until dynamic vsock CID state is plumbed through machined registration.";
      }
      {
        assertion = lib.all (
          share: share.proto == "virtiofs" || (isQEMU && share.proto == "9p")
        ) config.microvm.shares;
        message = "virtle supports virtiofs shares on both backends; 9p shares require agentspace.sandbox.backend = \"qemu\".";
      }
      {
        assertion = lib.all (interface: interface.type == "user") config.microvm.interfaces;
        message = "Only microvm.interfaces.*.type = \"user\" is supported by the managed virtle launcher.";
      }
      {
        # XXX: Replace this guard when Cloud Hypervisor networking is wired.
        assertion = isQEMU || config.microvm.interfaces == [ ];
        message = "Cloud Hypervisor networking integration is pending; set microvm.interfaces = lib.mkForce [ ] only for an explicitly network-free sandbox.";
      }
      {
        assertion = config.microvm.devices == [ ];
        message = "microvm.devices passthrough is unsupported by the direct virtle launcher.";
      }
      {
        assertion = config.microvm.preStart == "";
        message = "microvm.preStart is unsupported by the direct virtle launcher; use agentspace.sandbox.run.";
      }
      {
        assertion = config.microvm.extraArgsScript == null;
        message = "microvm.extraArgsScript is unsupported by the direct virtle launcher.";
      }
      {
        assertion = config.microvm.qemu.pcieRootPorts == [ ];
        message = "microvm.qemu.pcieRootPorts is unsupported by the direct virtle QEMU launcher.";
      }
      {
        assertion = isQEMU || !config.microvm.graphics.enable;
        message = "microvm.graphics requires agentspace.sandbox.backend = \"qemu\"; virtle's Cloud Hypervisor backend has no graphics transport.";
      }
      {
        assertion = isQEMU || !config.microvm.balloon;
        message = "agentspace.sandbox.balloon and microvm.balloon require agentspace.sandbox.backend = \"qemu\" until virtle supports Cloud Hypervisor balloon control.";
      }
      {
        assertion =
          isQEMU
          || (
            config.agentspace.sandbox.notifications.command == ""
            && config.agentspace.sandbox.notifications.states == [ ]
          );
        message = "agentspace.sandbox.notifications requires the QEMU backend's suspend/resume events.";
      }
      {
        assertion =
          isQEMU
          || (
            config.microvm.cpu == null
            && config.microvm.user == null
            && config.microvm.qemu.extraArgs == [ ]
            && config.microvm.qemu.machineOpts == null
          );
        message = "microvm.cpu, user, and QEMU arguments configure the QEMU backend and cannot be used with agentspace.sandbox.backend = \"cloud-hypervisor\".";
      }
      {
        assertion = isQEMU || config.microvm.cloud-hypervisor.platformOEMStrings == [ ];
        message = "microvm.cloud-hypervisor.platformOEMStrings is not supported by virtle's Cloud Hypervisor API configuration.";
      }
    ];
  };
}
