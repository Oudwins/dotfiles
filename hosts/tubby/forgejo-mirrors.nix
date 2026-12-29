# GitHub repos Forgejo keeps a pull mirror of, under config.my.username.
# Forgejo stores the token in each private mirror when it creates it, so after
# rotating the token, update it in those repos' mirror settings too.
{
  config,
  lib,
  ...
}:
let
  public = [
    "Oudwins/dotyear"
    "Oudwins/govalidbench"
    "Oudwins/spending-management"
    "Oudwins/timerlist"
    "thetmx/t3code"
  ];
  # Names stay out of this public repo.
  private = map (name: "Oudwins/${name}") config.my.forgejo.privateGithubMirrors;

  mirror =
    isPrivate: repo:
    lib.nameValuePair "${config.my.username}/${baseNameOf repo}" {
      settings.private = isPrivate;
      migrate = {
        clone_addr = "https://github.com/${repo}.git";
        mirror = true;
        authTokenFile = lib.mkIf isPrivate config.sops.secrets."forgejo/github-mirror-token".path;
      };
    };
in
{
  # Fine-grained, with read-only access to the contents of the private repos.
  sops.secrets."forgejo/github-mirror-token" = {
    owner = config.services.forgejo.user;
    restartUnits = [ "forgejo-repos.service" ];
  };

  services.forgejo.repos =
    lib.listToAttrs (map (mirror false) public ++ map (mirror true) private)
    // {
      # The homelab issue inbox files its issues here, so the mirror is private
      # though the repo is public: they hold hosts' logs.
      ${config.my.forgejo.inboxRepo} = {
        settings = {
          private = true;
          has_issues = true;
        };
        migrate = {
          clone_addr = "https://github.com/Oudwins/dotfiles.git";
          mirror = true;
        };
      };
    };
}
