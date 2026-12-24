# Lets Hermes read and send WhatsApp messages through whatsapp-mcp, and their
# media through the temp bucket (the whatsapp-media skill).
{ configLib, ... }:

{
  imports = [
    (configLib.relativeToRoot "modules/nixos/services/whatsapp-mcp")
    ./temp-bucket.nix
  ];

  services.hermes-agent.hermesHomeFiles."skills/whatsapp-media/SKILL.md" =
    configLib.relativeToRoot "agents/nix-skills/whatsapp-media/SKILL.md";
}
