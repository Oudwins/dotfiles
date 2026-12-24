# Edit this configuration file to define what should be installed on
# your system.  Help is available in the configuration.nix(5) man page
# and in the NixOS manual (accessible by running ‘nixos-help’).
{
  config,
  lib,
  pkgs,
  ...
}@args:

let
  rizos = name: "https://${config.my.services.${name}.subdomain}.r.${config.my.domain}";
  vela = name: "https://${config.my.services.${name}.subdomain}.vela.${config.my.domain}";
in
{
  imports = [
    args.inputs.nixos-hardware.nixosModules.lenovo-thinkpad-p14s-amd-gen2
    ./hardware-configuration.nix
    ./home.nix
    ../../roles/workstation.nix
  ];

  sops.defaultSopsFile = args.configLib.secretFile "sops/hosts/nixos.yaml";

  # Agents use rizos's LLM proxy and artifacts site ("r" is rizos's
  # my.server.location). Executor runs locally so Browse can reach this browser.
  # services.cli-proxy-api.address = rizos "llmproxy";
  services.cli-proxy-api.enable = true;
  agents.artifacts = {
    enable = true;
    # address = rizos "artifacts";
    address = vela "artifacts";
  };
  agents.executor.cloudflare.enable = true;

  # virtual keyboard tool
  programs.ydotool = {
    enable = true;
  };

  # Bootloader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  # IDK WHAT THIS DOES, FOR WORK PROGRAM TO CONNECT TO COMMAND LINE
  boot.kernelParams = [
    "console=ttyS0,115200"
    "console=tty1"
    # Run the Synaptics touchpad (LEN2073) over RMI4/SMBus instead of the PS/2
    # fallback, which misreads taps and drops out; the kernel suggests it at boot.
    "psmouse.synaptics_intertouch=1"
  ];

  networking.hostName = "nixos"; # Define your hostname.
  time.timeZone = "Europe/Madrid";
  networking.extraHosts = ''
    ${builtins.readFile ../../docs/hosts-file}
  '';
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.

  # Configure network proxy if necessary
  # networking.proxy.default = "http://user:password@proxy:port/";
  # networking.proxy.noProxy = "127.0.0.1,localhost,internal.domain";

  # List packages installed in system profile. To search, run:
  # $ nix search wget
  environment.systemPackages = with pkgs; [
    vim # Do not forget to add an editor to edit configuration.nix! The Nano editor is also installed by default.
    wget

    # graphene
    android-tools
  ];
  services.openssh = {
    enable = true;
    openFirewall = true;
    ports = [ 5555 ];
    settings = {
      PasswordAuthentication = false;
      KbdInteractiveAuthentication = false;
      PermitRootLogin = "no";
      AllowUsers = [ "tmx" ];
    };
  };
  services.fail2ban.enable = true;
  services.endlessh = {
    enable = true;
    port = 22;
    openFirewall = true;
  };

  # Open ports in the firewall.
  networking.firewall = {
    # T3 Code, reached from other devices over the tailnet only
    interfaces.tailscale0.allowedTCPPorts = [ 3773 ];
    # allowedTCPPorts = [
    #   42000
    #   42001
    # ];
    # allowedUDPPorts = [
    #   5353
    # ];
  };
  #networking.firewall.allowedTCPPorts = [ ... ];
  # networking.firewall.allowedUDPPorts = [ ... ];
  # Or disable the firewall altogether.
  # networking.firewall.enable = false;

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "23.11"; # Did you read the comment?
}
