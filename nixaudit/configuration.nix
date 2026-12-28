# NixOS Server Configuration for the Nightly Audit Container (nixaudit)
{ config, pkgs, ... }:

{
  imports = [
    ../common-lxc.nix
    ../hosts.nix
    ./audit.nix
    ./deep.nix
  ];

  # Networking
  networking = {
    hostName = "nixaudit";

    # Static IP Configuration matching the nixaudit server setup
    useDHCP = false;

    # The container firewall stays off like everywhere else, but that is NOT the
    # whole story here: audit.nix installs an output-chain rule confined to the
    # audit user. The container has no inbound services at all, so nothing needs
    # to be reachable.
    firewall = {
      enable = false;
    };
  };
}
