{ buildGoModule }:
buildGoModule {
  pname = "soulbeet-tag";
  version = "0.1.0";
  src = ./.;
  # The first-run helper also runs inside the distroless Soulbeet image.
  env.CGO_ENABLED = "0";
  vendorHash = null;
}
