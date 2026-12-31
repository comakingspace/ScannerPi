{
  description = "Raspberry Pi document scanner that uploads to Nextcloud";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-26.11";

  outputs = { self, nixpkgs }: {
    nixosModules.default = { config, lib, pkgs, ... }:
      let
        cfg = config.services.scannerpi;

        # The scripts are shared with the Ansible playbook, so fill in their
        # Jinja placeholders here. Credentials are read from the environment at
        # runtime to keep them out of the world-readable Nix store.
        renderScript = name:
          let
            text = builtins.replaceStrings
              [
                "{{ datafolder }}"
                "{{ cloud_url }}"
                "{{ cloud_user }}"
                "{{ cloud_pass }}"
                "{% raw %}"
                "{% endraw %}"
                "/bin/systemd-notify"
                "mktemp -p /run "
              ]
              [
                cfg.dataDir
                "$CLOUD_URL"
                "$CLOUD_USER"
                "$CLOUD_PASS"
                ""
                ""
                "systemd-notify"
                "mktemp -p \"$RUNTIME_DIRECTORY\" "
              ]
              (builtins.readFile (./Ansible/templates + "/${name}.sh"));
          in
          assert lib.assertMsg (!lib.hasInfix "{{" text && !lib.hasInfix "{%" text)
            "${name}.sh contains a Jinja placeholder that flake.nix does not handle";
          pkgs.writeShellScript name text;

        commonServiceConfig = {
          Type = "notify";
          # systemd-notify runs as a child of the script, not as the main PID.
          NotifyAccess = "all";
          User = "scannerpi";
          Group = "scanner";
          Restart = "always";
          NoNewPrivileges = true;
          PrivateTmp = true;
          ProtectHome = "read-only";
          ProtectSystem = "strict";
          ReadWritePaths = [ cfg.dataDir ];
        };
      in
      {
        options.services.scannerpi = {
          enable = lib.mkEnableOption "automatic document scanning and Nextcloud upload";

          dataDir = lib.mkOption {
            type = lib.types.str;
            default = "/var/lib/scannerpi";
            description = "Where scans are written before upload.";
          };

          environmentFile = lib.mkOption {
            type = lib.types.str;
            example = "/etc/scannerpi.env";
            description = ''
              File on the target machine that sets CLOUD_URL (no trailing slash),
              CLOUD_USER (share token) and CLOUD_PASS (share password). Must be
              an absolute path outside the Nix store; root-only access is enough.
            '';
          };
        };

        config = lib.mkIf cfg.enable {
          hardware.sane.enable = true;

          # Canon P-208II
          services.udev.extraRules =
            builtins.readFile ./Ansible/templates/99-canon-scanner.rules;

          users.users.scannerpi = {
            isSystemUser = true;
            group = "scanner";
          };

          systemd.tmpfiles.rules = [ "d ${cfg.dataDir} 0750 scannerpi scanner - -" ];

          systemd.services.scand = {
            description = "Scan documents from the feeder";
            wantedBy = [ "multi-user.target" ];
            path = [ config.hardware.sane.backends-package pkgs.imagemagick ];
            environment = {
              # NixOS only sets these for login sessions, not for services.
              SANE_CONFIG_DIR = "/etc/sane-config";
              LD_LIBRARY_PATH = "/etc/sane-libs";
            };
            serviceConfig = commonServiceConfig // {
              ExecStart = renderScript "scand";
              RuntimeDirectory = "scand";
              ReadWritePaths = [ cfg.dataDir "-/var/lock/sane" ];
              RestartSec = 60;
              TimeoutSec = 100;
              WatchdogSec = 100;
            };
          };

          systemd.services.uploadd = {
            description = "Upload scanned documents to Nextcloud";
            wantedBy = [ "multi-user.target" ];
            wants = [ "network-online.target" ];
            after = [ "network-online.target" ];
            path = [ pkgs.curl ];
            serviceConfig = commonServiceConfig // {
              ExecStart = renderScript "uploadd";
              EnvironmentFile = cfg.environmentFile;
              RestartSec = 15;
              TimeoutSec = 120;
              WatchdogSec = 120;
            };
          };
        };
      };
  };
}
