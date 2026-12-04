# The two 8TB HDDs as one btrfs raid1 pool (data and metadata on both drives),
# mounted at /srv/storage. A service keeps its data there by pointing its data
# path into the pool and adding RequiresMountsFor for it. Kept apart from the
# NVMe layout so the drives can be formatted on the running host without
# touching the root disk:
#   sudo nix run github:nix-community/disko -- --mode format hosts/vela/storage.nix
#
# disko formats disks in name order, and mkfs.btrfs needs every member, so the
# filesystem is declared on hdd2 and lists hdd1's partition as the other device.
{
  disko.devices.disk = {
    hdd1 = {
      type = "disk";
      device = "/dev/disk/by-id/ata-ST8000DM004-2U9188_ZR16MFXG";
      content = {
        type = "gpt";
        partitions.data.size = "100%";
      };
    };
    hdd2 = {
      type = "disk";
      device = "/dev/disk/by-id/ata-ST8000DM004-2U9188_WSC36290";
      content = {
        type = "gpt";
        partitions.data = {
          size = "100%";
          content = {
            type = "btrfs";
            extraArgs = [
              "-L storage"
              "-d raid1"
              "-m raid1"
              "/dev/disk/by-partlabel/disk-hdd1-data"
            ];
            mountpoint = "/srv/storage";
            # nofail: with a drive gone the raid won't mount, and the host must
            # still boot to stay reachable; services on it wait for the mount.
            # nofail also drops the mount's ordering before boot's tmpfiles run,
            # which would then create services' directories on the NVMe below.
            mountOptions = [
              "compress=zstd"
              "noatime"
              "nofail"
              "x-systemd.before=systemd-tmpfiles-setup.service"
            ];
          };
        };
      };
    };
  };
}
