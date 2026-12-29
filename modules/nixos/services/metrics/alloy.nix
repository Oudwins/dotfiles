# Grafana Alloy, which runs whatever ./logs-agent.nix and ./metrics-agent.nix
# put in /etc/alloy.
{
  services.alloy = {
    enable = true;
    extraFlags = [ "--disable-reporting" ];
  };
}
