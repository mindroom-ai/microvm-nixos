{ config, lib, ... }:
let
  cfg = config.mindroom.runtime;
  constants = import ./constants.nix;
in
{
  # The MindRoom source checkout is only needed when at least one agent
  # runtime is enabled.
  services.git-repo-checkouts = lib.mkIf (cfg.lab.enable || cfg.chat.enable) {
    enable = true;
    repositories.mindroom = {
      path = "/srv/mindroom";
      url = "https://github.com/mindroom-ai/mindroom.git";
      branch = "main";
      rev = constants.mindroomRev;
      user = cfg.user;
      group = cfg.group;
    };
  };

  # systemd's EnvironmentFile values override these deployment defaults.
  systemd.services.mindroom-lab.environment = lib.mkIf cfg.lab.enable {
    MATRIX_PUBLIC_HOMESERVER = "https://${constants.siteDomain}";
    MINDROOM_PUBLIC_URL = "https://${constants.siteDomain}";
    MINDROOM_CONNECTIONS_ALLOWED_ORIGINS = builtins.toJSON [ "https://${constants.publicChatDomain}" ];
  };
}
