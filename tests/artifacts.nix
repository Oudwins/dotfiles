# VM test of modules/nixos/services/artifacts: RustFS with its provisioning,
# the upload server and both nginx sites, with `artifact publish` uploading
# versions to the site's /_upload/ through a stand-in for Agent Vault's router
# (an nginx location adding the token), `artifact list`, `pull` and `comments`
# reading through it, and headless Chromium commenting on an artifact in the
# toolbar and browsing the gallery as a Tailscale user (stand-ins for
# tailscale-nginx-auth and tailscaled name people and machines). Run from
# the repo root; a stand-in for cloudflared covers the toolbar's Share. The
# screenshots land in result/shots:
#
#   nix build -L --impure --expr 'import ./tests/artifacts.nix { }'
{
  flake ? builtins.getFlake (toString ../.),
  system ? "x86_64-linux",
}:

let
  pkgs = import flake.inputs.nixpkgs {
    inherit system;
    overlays = builtins.attrValues flake.outputs.overlays;
  };
  inherit (pkgs) lib;
  configLib = import ../lib {
    inherit lib configLib;
    inherit (flake.inputs) secrets;
  };
  host = "artifacts.r.test";
  rawHost = "artifacts-raw.r.test";
  noTls = {
    useACMEHost = lib.mkForce null;
    addSSL = lib.mkForce false;
  };
  token = "test-upload-token";
  artifactsSecret = "test-artifacts-secret";
  # The shared secrets file, encrypted to a throwaway age key.
  testSecrets =
    pkgs.runCommand "artifacts-test-secrets"
      {
        nativeBuildInputs = [
          pkgs.age
          pkgs.sops
        ];
      }
      ''
            mkdir $out
            age-keygen -o $out/key.txt 2>/dev/null
            cat > artifacts.yaml <<'EOF'
        artifacts:
          token: ${token}
          rustfs-secret-key: ${artifactsSecret}
          rustfs-env: |
            RUSTFS_ACCESS_KEY=test-root
            RUSTFS_SECRET_KEY=test-root-secret
        EOF
            sops encrypt --age "$(age-keygen -y $out/key.txt)" artifacts.yaml > $out/artifacts.yaml
      '';
  # Answers tailscale-nginx-auth's socket like it: requests from this machine
  # are ada's, and anything else isn't on the tailnet.
  fakeTailscaleAuth = pkgs.writers.writePython3Bin "tailscale-nginx-auth" { } ''
    import http.server
    import socket


    class Auth(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.headers.get("Remote-Addr") != "127.0.0.1":
                self.send_response(401)
                self.end_headers()
                return
            self.send_response(204)
            self.send_header("Tailscale-Login", "ada")
            self.send_header("Tailscale-User", "ada@example.com")
            self.end_headers()

        def log_message(self, *args):
            pass


    # The unit may only open Unix sockets; systemd passes the listening one.
    class Server(http.server.HTTPServer):
        address_family = socket.AF_UNIX


    server = Server("", Auth, bind_and_activate=False)
    server.socket = socket.socket(fileno=3)
    server.serve_forever()
  '';
  # Answers tailscaled's LocalAPI like it: this machine is ada's rizos, and
  # any other address is bob's laptop.
  fakeTailscaled = pkgs.writers.writePython3Bin "fake-tailscaled" { } ''
    import http.server
    import json
    import socket

    ANSWERS = {
        "/localapi/v0/status": {
            "Self": {"DNSName": "rizos.test.ts.net.", "UserID": 1},
            "User": {"1": {"LoginName": "ada@example.com"}},
        },
        "/localapi/v0/whois": {
            "Node": {"Name": "laptop.test.ts.net."},
            "UserProfile": {"LoginName": "bob@example.com"},
        },
    }


    class LocalAPI(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            answer = ANSWERS.get(self.path.split("?")[0])
            self.send_response(200 if answer else 404)
            self.end_headers()
            self.wfile.write(json.dumps(answer).encode())

        def log_message(self, *args):
            pass


    class Server(http.server.HTTPServer):
        address_family = socket.AF_UNIX


    server = Server("", LocalAPI, bind_and_activate=False)
    server.socket = socket.socket(fileno=3)
    server.serve_forever()
  '';
  # Stands in for `cloudflared tunnel --url <origin>` in the share container:
  # announces a quick tunnel at a new random hostname and, as Cloudflare's
  # edge would, forwards what reaches the container's port 8443 to the origin
  # on its loopback, until it's stopped.
  fakeTunnel = pkgs.writers.writePython3Bin "cloudflared" { } ''
    import random
    import socket
    import sys
    import threading
    import urllib.parse

    origin = urllib.parse.urlsplit(sys.argv[-1])
    listener = socket.create_server(("0.0.0.0", 8443))


    def pipe(source, target):
        try:
            while data := source.recv(65536):
                target.sendall(data)
            target.shutdown(socket.SHUT_WR)
        except OSError:
            pass


    host = f"fake-{random.randrange(16 ** 8):08x}.trycloudflare.com"
    print(f"INF |  https://{host}  |", file=sys.stderr, flush=True)
    while True:
        client, _ = listener.accept()
        upstream = socket.create_connection((origin.hostname, origin.port))
        for ends in [(client, upstream), (upstream, client)]:
            threading.Thread(target=pipe, args=ends, daemon=True).start()
  '';
  browser = pkgs.python3.withPackages (ps: [ ps.playwright ]);
  # Comments on an artifact in the toolbar, as a person would, and checks what
  # the agent side sees. Takes the artifact's ID and the directory it was
  # published from, which it republishes as version 2.
  commentInBrowser = pkgs.writeText "comment-in-browser.py" ''
    import json
    import pathlib
    import subprocess
    import sys

    from playwright.sync_api import expect, sync_playwright

    site, source = sys.argv[1:]
    shots = pathlib.Path("/tmp/shots")
    shots.mkdir(exist_ok=True)


    def cli(*args):
        return subprocess.run(["artifact", *args], check=True, capture_output=True, text=True).stdout


    def threads():
        return json.loads(cli("comments", "list", site, "-all", "-json"))


    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        page = browser.new_page(viewport={"width": 1280, "height": 720})
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.goto(f"http://${host}/{site}/")
        frame = page.frame_locator("#frame")
        expect(frame.locator("#target")).to_contain_text("38%")
        expect(page.locator("#toolbar")).to_contain_text("v1 · latest")
        comment_button = page.get_by_role("button", name="Comment", exact=True)

        # A text selection is a quote anchor.
        comment_button.click()
        box = frame.locator("#target").bounding_box()
        page.mouse.move(box["x"] + 1, box["y"] + box["height"] / 2)
        page.mouse.down()
        page.mouse.move(box["x"] + 150, box["y"] + box["height"] / 2, steps=8)
        page.mouse.up()
        composer = page.locator(".card.on")
        expect(composer).to_contain_text("New comment")
        composer.locator("textarea").fill("Is this number right?")
        composer.get_by_label("Send to agent").check()
        composer.get_by_role("button", name="Comment").click()
        expect(page.locator("[data-thread]")).to_have_count(1)
        expect(page.locator("#panel")).to_contain_text("ada@example.com")

        # Comment mode is still on. A click is an element pin; links don't
        # navigate while commenting, and Shift+Enter posts.
        frame.locator("#link").click()
        composer.locator("textarea").fill("Point this somewhere else")
        composer.locator("textarea").press("Shift+Enter")
        expect(page.locator("[data-thread]")).to_have_count(2)
        page.get_by_role("button", name="Commenting…").click()
        expect(comment_button).to_be_visible()
        expect(page.locator("#panel")).not_to_contain_text("not on this version")
        assert page.url == f"http://${host}/{site}/", page.url
        page.screenshot(path=shots / "1-comments.png")

        quote, pin = sorted(threads(), key=lambda t: "quote" in t["anchor"], reverse=True)
        assert quote["anchor"]["quote"]["exact"].startswith("Latency regressed"), quote
        assert quote["sent_to_claude"] and quote["version"] == 1, quote
        assert pin["anchor"]["selector"] == "#link" and "pin" in pin["anchor"], pin

        # The artifact's own scripts can't comment as the viewer: a JSON
        # request needs a preflight that fails, and a simple one is refused.
        result = frame.locator("body").evaluate("""async (body, url) => {
          try {
            await fetch(url, {method: "POST", headers: {"Content-Type": "application/json"}, body: "{}"});
            return "sent";
          } catch (error) {
            return "blocked";
          }
        }""", f"http://${host}/_api/{site}/threads")
        assert result == "blocked", result
        frame.locator("body").evaluate(
            """(body, url) => fetch(url, {method: "POST", mode: "no-cors", body: JSON.stringify({version: 1, text: "forged"})})""",
            f"http://${host}/_api/{site}/threads",
        )

        # An agent replies, and publishes version 2 without the quoted text.
        cli("comments", "reply", site, quote["id"], "-m", "Fixed in v2")
        page.wait_for_timeout(500)
        target = pathlib.Path(source) / "index.html"
        target.write_text(target.read_text().replace("Latency regressed by 38% after the cache change.", "Latency is back to normal."))
        cli("publish", "-id", site, source)
        expect(page.locator("#toast")).to_contain_text("v2 was published", timeout=30000)
        page.locator("#toast").get_by_role("button", name="View").click()
        expect(frame.locator("#target")).to_contain_text("back to normal")
        expect(page.locator("#toolbar")).to_contain_text("v2 · latest")
        expect(page.locator("#panel")).to_contain_text("Fixed in v2")
        expect(page.locator(f"[data-thread='{quote['id']}']")).to_contain_text("not on this version")
        expect(page.locator(f"[data-thread='{pin['id']}']")).not_to_contain_text("not on this version")
        page.screenshot(path=shots / "2-new-version.png")

        # The version menu goes back to v1, where the quote is found again.
        page.get_by_role("button", name="v2 · latest ▾").click()
        page.locator("#menu").get_by_role("button", name="v1").click()
        expect(frame.locator("#target")).to_contain_text("38%")
        assert page.url == f"http://${host}/{site}/?v=1", page.url
        expect(page.locator("#panel")).not_to_contain_text("not on this version")
        page.screenshot(path=shots / "3-old-version.png")

        assert not any(c["text"] == "forged" for t in threads() for c in t["comments"]), threads()
        assert not errors, errors
        browser.close()
  '';
  # Shares version 1 of an artifact from the toolbar, opens the link as a
  # guest would, through the fake tunnel, then revokes it. Takes the
  # artifact's ID and the share container's address.
  shareInBrowser = pkgs.writeText "share-in-browser.py" ''
    import pathlib
    import re
    import sys

    from playwright.sync_api import Error, expect, sync_playwright

    site, container = sys.argv[1:]
    shots = pathlib.Path("/tmp/shots")
    shots.mkdir(exist_ok=True)


    def at_origin(url):
        token = re.fullmatch(r"https://fake-[0-9a-f]{8}\.trycloudflare\.com/([0-9a-f]{32})/.*", url).group(1)
        return f"http://{container}:8443/{token}/"


    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        page = browser.new_page(viewport={"width": 1280, "height": 720})
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.goto(f"http://${host}/{site}/?v=1")
        expect(page.locator("#toolbar")).to_contain_text("v1")
        page.get_by_role("button", name="Share", exact=True).click()
        menu = page.locator("#share")
        expect(menu.get_by_label("Expires after")).to_have_value("72")
        menu.get_by_label("Expires after").select_option("24")
        menu.get_by_role("button", name="Create link").click()
        link = menu.locator("[data-share]")
        expect(link).to_have_count(1)
        expect(link).to_contain_text("v1")
        expect(link).to_contain_text("expires in 23h")
        url = link.locator("input").input_value()
        link.get_by_role("button", name="Copy").click()
        expect(link.get_by_role("button", name="Copied")).to_be_visible()
        page.screenshot(path=shots / "5-share.png")

        # A guest gets version 1, without the toolbar or a login.
        guest = browser.new_page()
        guest.goto(at_origin(url))
        expect(guest.locator("#target")).to_contain_text("38%")
        assert guest.locator("#toolbar").count() == 0
        assert "_bridge.js" not in guest.content()

        # Revoked, it's gone at once: a 404, or no tunnel once it was the last.
        link.get_by_role("button", name="Revoke").click()
        expect(link).to_have_count(0)
        try:
            response = guest.goto(at_origin(url))
            assert response.status == 404, response.status
        except Error as error:
            assert "ERR_CONNECTION_REFUSED" in str(error), error
        assert not errors, errors
        browser.close()
  '';
  # Browses the gallery at / as a person would. Takes the IDs it should list.
  galleryInBrowser = pkgs.writeText "gallery-in-browser.py" ''
    import pathlib
    import sys

    from playwright.sync_api import expect, sync_playwright

    site, notes, review, direct = sys.argv[1:]
    shots = pathlib.Path("/tmp/shots")
    shots.mkdir(exist_ok=True)

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        page = browser.new_page(viewport={"width": 1280, "height": 800})
        errors = []
        page.on("pageerror", lambda error: errors.append(str(error)))
        page.goto("http://${host}/")
        cards = page.locator(".card:visible")
        expect(cards).to_have_count(4)
        review_card = page.locator(f".card[href='/{review}/']")
        expect(review_card).to_contain_text("Review")
        expect(review_card).to_contain_text("ada@example.com · rizos")
        # Sites preview live, sandboxed; the review's threads show.
        expect(review_card.locator("iframe")).to_have_attribute("src", f"http://${rawHost}/{review}/@2/")
        expect(review_card.locator("iframe")).to_have_attribute("sandbox", "allow-scripts allow-same-origin")
        expect(review_card.locator(".b.agent")).to_be_visible()
        expect(page.locator(f".card[href='/{direct}/']")).to_contain_text("bob@example.com · laptop")
        expect(page.frame_locator(f".card[href='/{direct}/'] iframe").locator("body")).to_contain_text("drawn by a module")
        page.screenshot(path=shots / "4-gallery.png")

        # Search by file name, as you type, without reloading the previews.
        page.locator("iframe").first.evaluate("frame => frame.dataset.kept = 'yes'")
        page.get_by_label("Search artifacts").fill("a page")
        expect(cards).to_have_count(1)
        expect(cards.first).to_contain_text("sub/a page.html")
        assert "q=a+page" in page.url, page.url
        page.get_by_label("Search artifacts").fill("")
        expect(cards).to_have_count(4)
        assert page.locator("iframe[data-kept=yes]").count() == 1, "a preview was rebuilt"

        # Kind tabs, the publisher menu and sorting.
        page.get_by_role("tab", name="Docs").click()
        expect(cards).to_have_count(0)
        expect(page.locator(".empty")).to_contain_text("No docs")
        page.get_by_role("tab", name="All").click()
        page.get_by_label("Publisher").select_option("bob@example.com")
        expect(cards).to_have_count(1)
        page.get_by_label("Publisher").select_option("")
        page.get_by_role("button", name="Largest").click()
        order = [page.locator(f".card[href^='/{id}/']").evaluate("card => Number(card.style.order)") for id in [site, notes]]
        assert order[0] < order[1], order

        page.get_by_label("Search artifacts").fill("nothing like this")
        expect(page.locator(".empty")).to_contain_text("No artifacts match")
        page.locator(".empty").get_by_role("button", name="Clear search").click()
        page.get_by_role("button", name="List").click()
        expect(page.locator(".li")).to_have_count(4)
        page.locator(f".li[href='/{review}/']").click()
        expect(page.locator("#toolbar")).to_contain_text("v2 · latest")

        assert not errors, errors
        browser.close()
  '';
in
pkgs.testers.runNixOSTest {
  name = "artifacts";
  # runNixOSTest already uses this pkgs, overlays included.
  node = {
    specialArgs = {
      inherit (flake) inputs;
      inherit configLib;
    };
  };

  nodes.machine = {
    imports = [
      ../modules/shared/my.nix
      ../modules/shared/dashboard
      ../modules/nixos/services/artifacts/sharing.nix
      flake.inputs.sops-nix.nixosModules.sops
    ];
    # Declared by roles/server on real hosts.
    options.my.server.location = lib.mkOption { type = lib.types.str; };
    config = {
      my.domain = "test";
      my.server.location = "r";
      my.tailnet = "test.ts.net";
      virtualisation.memorySize = 4096;
      # Room for the share container's image.
      virtualisation.diskSize = 4096;
      # Otherwise dhcpcd takes each new container interface and rewrites
      # resolv.conf under the browser.
      networking.dhcpcd.denyInterfaces = [
        "veth*"
        "br-*"
        "docker*"
      ];
      services.tailscaleAuth.package = fakeTailscaleAuth;
      services.tailscale.enable = lib.mkForce false;
      systemd.sockets.fake-tailscaled = {
        wantedBy = [ "sockets.target" ];
        listenStreams = [ "/run/tailscale/tailscaled.sock" ];
        socketConfig.SocketMode = "0666";
      };
      systemd.services.fake-tailscaled.serviceConfig.ExecStart = lib.getExe fakeTailscaled;

      # sops-nix won't read a key from the store, so it's installed to /etc first.
      environment.etc."sops-test-key.txt".source = "${testSecrets}/key.txt";
      system.activationScripts.setupSecrets.deps = [ "etc" ];
      sops.age.keyFile = "/etc/sops-test-key.txt";
      sops.age.sshKeyPaths = [ ];
      sops.gnupg.sshKeyPaths = [ ];
      sops.secrets =
        lib.genAttrs [ "artifacts/rustfs-env" "artifacts/rustfs-secret-key" "artifacts/token" ]
          (_: {
            sopsFile = lib.mkForce "${testSecrets}/artifacts.yaml";
          });
      # Run the scanner, which applies lifecycle expiry, every second.
      services.rustfs.settings = {
        RUSTFS_SCANNER_CYCLE = "1";
        RUSTFS_SCANNER_START_DELAY_SECS = "1";
        RUSTFS_DATA_USAGE_UPDATE_DIR_CYCLES = "1";
      };
      services.share.tunnelPackage = fakeTunnel;
      # Covers provisioning a bucket without a policy or lifecycle rules.
      services.rustfs.buckets.private = { };

      # No certificates in the test: serve the sites over plain HTTP.
      services.nginx.virtualHosts.${host} = noTls;
      services.nginx.virtualHosts.${rawHost} = noTls;
      # Stands in for Agent Vault's router, which adds the token and forwards
      # to the artifacts site (agents.artifacts in roles/agents.nix).
      services.nginx.virtualHosts.router = {
        listen = [
          {
            addr = "127.0.0.1";
            port = 28760;
          }
        ];
        locations."/artifacts/" = {
          proxyPass = "http://127.0.0.1/";
          extraConfig = ''
            proxy_set_header Host ${host};
            proxy_set_header Authorization "Bearer ${token}";
            client_max_body_size 0;
          '';
        };
      };

      networking.hosts."127.0.0.1" = [
        host
        rawHost
      ];

      environment.systemPackages = [
        pkgs.artifact
        browser
      ];
      environment.variables = {
        ARTIFACT_UPLOAD_URL = "http://127.0.0.1:28760/artifacts/_upload";
        ARTIFACT_PUBLIC_URL = "https://${host}";
        PLAYWRIGHT_BROWSERS_PATH = "${pkgs.playwright-driver.browsers}";
      };
      fonts.packages = [ pkgs.dejavu_fonts ];
    };
  };

  testScript = ''
    import json
    import re

    machine.wait_for_unit("artifact-upload.service")
    machine.wait_for_open_port(80)
    server = "--unix-socket /run/artifact-upload.sock http://localhost/_upload"

    def get(path, expect=200, host="${host}", ip="127.0.0.1"):
        out = machine.succeed(
            f"curl -s -o /tmp/body -w '%{{http_code}}|%{{content_type}}|%{{redirect_url}}' -H 'Host: {host}' http://{ip}{path}"
        )
        status, content_type, location = out.split("|")
        assert int(status) == expect, f"GET {host}{path}: {out}"
        return machine.succeed("cat /tmp/body"), content_type, location

    def raw(path, expect=200):
        return get(path, expect, host="${rawHost}")

    with subtest("the upload server rejects requests without the token, and only nginx reaches it"):
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT --data x {server}/x/index.html")
        assert status == "401", status
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT -H 'Authorization: Bearer wrong' --data x {server}/x/index.html")
        assert status == "401", status
        status = machine.succeed(f"setpriv --reuid=nobody --regid=nogroup --clear-groups curl -s -o /dev/null -w '%{{http_code}}' {server}/ || true")
        assert status == "000", f"the socket as another user: {status}"
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X PUT --data x -H 'Host: ${host}' http://127.0.0.1/_upload/x/index.html")
        assert status == "401", f"PUT to the site's /_upload/ without the token: {status}"
        # nginx refuses on the declared length, before reading any body.
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X PUT --data x -H 'Content-Length: 300000000' -H 'Host: ${host}' http://127.0.0.1/_upload/x/big.bin || true")
        assert status == "413", f"oversized PUT to the site's /_upload/: {status}"
        status = machine.succeed(f"curl -s --path-as-is -o /dev/null -w '%{{http_code}}' -X PUT -H 'Authorization: Bearer ${token}' --data x {server}/x/../y")
        assert status == "400", status

    with subtest("a directory is published as version 1, behind the toolbar"):
        machine.succeed(
            "mkdir -p /tmp/Site/sub /tmp/Site/.git",
            "echo '<h1>Report</h1>' > /tmp/Site/index.html",
            "echo 'body{}' > /tmp/Site/style.css",
            "echo 'sub page' > '/tmp/Site/sub/a page.html'",
            "echo secret > /tmp/Site/.env",
            "echo secret > /tmp/Site/.git/config",
        )
        url = machine.succeed("artifact publish /tmp/Site").strip()
        match = re.fullmatch(r"https://${host}/(site-[0-9a-f]{8})/", url)
        assert match, url
        site = match.group(1)

        body, content_type, _ = get(f"/{site}/")
        assert '"rawHost":"${rawHost}"' in body and 'id="frame"' in body and content_type.startswith("text/html"), (body, content_type)
        _, _, location = raw(f"/{site}/sub/a%20page.html?x=1", expect=302)
        assert location.endswith(f"/{site}/@1/sub/a%20page.html?x=1"), location
        body, content_type, _ = raw(f"/{site}/@1/")
        assert body.startswith("<h1>Report</h1>") and content_type.startswith("text/html"), (body, content_type)
        assert body.rstrip().endswith('<script src="/_bridge.js"></script>'), body
        body, content_type, _ = raw(f"/{site}/@1/style.css")
        assert body == "body{}\n" and content_type.startswith("text/css"), (body, content_type)
        body, _, _ = raw(f"/{site}/@1/sub/a%20page.html")
        assert "sub page" in body, body
        for hidden in [".env", ".git/config"]:
            raw(f"/{site}/@1/{hidden}", expect=404)
        body, content_type, _ = raw("/_bridge.js")
        assert '"${host}"' in body and "javascript" in content_type, content_type
        out = machine.succeed(f"curl -sI -H 'Host: ${rawHost}' http://127.0.0.1/{site}/@1/")
        assert "Content-Security-Policy: frame-ancestors ${host}" in out, out

    def publish(path, id=None):
        flag = f"-id {id} " if id else ""
        url = machine.succeed(f"artifact publish {flag}{path}").strip()
        return url.removeprefix("https://${host}/").split("/")[0]

    with subtest("-id publishes a new version and keeps the old one"):
        machine.succeed("echo one > /tmp/notes.html")
        url = machine.succeed("artifact publish /tmp/notes.html").strip()
        match = re.fullmatch(r"https://${host}/(notes-[0-9a-f]{8})/notes.html", url)
        assert match, url
        notes = match.group(1)
        machine.succeed("echo two > /tmp/notes.html")
        assert publish("/tmp/notes.html", notes) == notes
        _, _, location = raw(f"/{notes}/notes.html", expect=302)
        assert location.endswith(f"/{notes}/@2/notes.html"), location
        for version, text in [(1, "one"), (2, "two")]:
            body, _, _ = raw(f"/{notes}/@{version}/notes.html")
            assert body.startswith(text), body

    with subtest("only generated IDs are accepted, so agents can't share one by name"):
        machine.fail("artifact publish -id notes /tmp/notes.html")
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X POST --data '{}' http://127.0.0.1:28760/artifacts/_upload/notes/versions")
        assert status == "400", f"version of an invented ID through the router: {status}"
        get("/notes/notes.html", expect=404)
        raw("/notes/notes.html", expect=404)
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT --data x http://127.0.0.1:28760/artifacts/_upload/{notes}/@1/x.html")
        assert status == "409", f"PUT into a committed version: {status}"

    with subtest("nothing can enumerate or change artifacts anonymously"):
        # / is the gallery, which lists nothing itself; its list needs a login.
        body, _, _ = get("/")
        assert '"rawHost":"${rawHost}"' in body and site not in body, body
        ip = machine.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Host: ${host}' http://{ip}/_api/")
        assert status == "401", f"the gallery's list from off the tailnet: {status}"
        raw("/", expect=404)
        raw(f"/{notes}/@2/missing.html", expect=404)
        for host in ["${host}", "${rawHost}"]:
            status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -X PUT --data x -H 'Host: {host}' http://127.0.0.1/{site}/index.html")
            assert status == "403", f"PUT through {host}: {status}"
        listing = machine.succeed("curl -s -w ' %{http_code}' http://127.0.0.1:9000/artifacts/")
        assert listing.endswith(" 403"), f"anonymous bucket listing: {listing}"
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -X PUT --data x http://127.0.0.1:9000/artifacts/anon.html")
        assert status == "403", f"anonymous PUT: {status}"

    # Objects are public, so reading them with the key is allowed anyway.
    with subtest("the upload server's key can write and list but not delete"):
        machine.succeed("RC_CONFIG_DIR=/tmp/rc rc alias set up http://127.0.0.1:9000 artifacts ${artifactsSecret}")
        machine.succeed("echo x > /tmp/x.txt && RC_CONFIG_DIR=/tmp/rc rc put /tmp/x.txt up/artifacts/x.txt")
        machine.succeed("RC_CONFIG_DIR=/tmp/rc rc object list up/artifacts")
        machine.fail(f"RC_CONFIG_DIR=/tmp/rc rc object remove up/artifacts/{site}/@1/index.html")
        raw(f"/{site}/@1/")

    with subtest("artifacts are listed only with the token, with their latest version"):
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {server}/")
        assert status == "401", f"listing without the token: {status}"
        status = machine.succeed("curl -s -o /dev/null -w '%{http_code}' -H 'Host: ${host}' http://127.0.0.1/_upload/")
        assert status == "401", f"listing through the site without the token: {status}"
        listing = json.loads(machine.succeed("artifact list -json"))
        by_id = {a["id"]: a for a in listing}
        assert set(by_id) == {site, notes}, listing
        assert sorted(f["path"] for f in by_id[site]["files"]) == ["index.html", "style.css", "sub/a page.html"], listing
        assert by_id[notes]["url"] == f"https://${host}/{notes}/" and by_id[notes]["version"] == 2, listing
        assert f"https://${host}/{site}/" in machine.succeed("artifact list")

    with subtest("an artifact is pulled with its directory structure, at any version"):
        machine.succeed(f"artifact pull https://${host}/{site}/ /tmp/pulled")
        machine.succeed("diff -r -x .env -x .git /tmp/Site /tmp/pulled")
        machine.fail(f"artifact pull {site} /tmp/pulled")
        machine.succeed(f"artifact pull -version 1 {notes} /tmp/notes-v1 && grep -qx one /tmp/notes-v1/notes.html")

    with subtest("only the viewer's Tailscale login can comment, from the artifacts site"):
        api = "-H 'Host: ${host}' -H 'Content-Type: application/json'"
        app = "-H 'Origin: http://${host}'"
        new = '{"version":1,"anchor":{"label":"the heading"},"text":"Bigger?"}'
        ip = machine.succeed("ip -4 -o addr show eth1 | awk '{print $4}' | cut -d/ -f1").strip()
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {api} {app} -H 'X-Webauth-Login: mallory' --data '{new}' http://{ip}/_api/{site}/threads")
        assert status == "401", f"comment from off the tailnet: {status}"
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' {api} -H 'Origin: http://${rawHost}' --data '{new}' http://127.0.0.1/_api/{site}/threads")
        assert status == "403", f"comment from the raw site: {status}"
        status = machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' -H 'Content-Type: application/json' {app} -H 'X-Webauth-Login: mallory' --data '{new}' http://127.0.0.1:28760/artifacts/_upload/_api/{site}/threads")
        assert status == "400", f"toolbar API through the agents' /_upload/: {status}"
        created = json.loads(machine.succeed(f"curl -sf {api} {app} -H 'X-Webauth-Login: mallory' --data '{new}' http://127.0.0.1/_api/{site}/threads"))
        assert created["comments"][0]["author"] == "ada@example.com", created
        out = machine.succeed(f"artifact comments list {site}")
        assert "ada@example.com: Bigger?" in out and "on the heading" in out, out
        machine.succeed(f"artifact comments resolve {site} {created['id']} -m Done")
        assert machine.succeed(f"artifact comments list {site}").strip() == "", "resolved thread still open"

    with subtest("watch reports new versions"):
        machine.succeed(f"(artifact watch {notes} -interval 1 -count 1 -json > /tmp/watch 2>/dev/null &)")
        machine.sleep(2)
        publish("/tmp/notes.html", notes)
        machine.wait_until_succeeds("grep -q . /tmp/watch", timeout=30)
        event = json.loads(machine.succeed("cat /tmp/watch"))
        assert event == {"event": "version", "version": "3", "previous": "2"}, event

    with subtest("a person comments in the toolbar and an agent answers with a new version"):
        machine.succeed(
            "mkdir -p /tmp/Review",
            "cat > /tmp/Review/index.html <<'EOF'\n"
            "<!doctype html><html><head><title>Review</title></head><body>\n"
            "<h1>Quarterly report</h1>\n"
            "<p id='target'>Latency regressed by 38% after the cache change.</p>\n"
            "<p><a id='link' href='https://example.com/'>Source data</a></p>\n"
            "</body></html>\n"
            "EOF",
        )
        review = publish("/tmp/Review")
        machine.succeed(f"python3 ${commentInBrowser} {review} /tmp/Review >&2")

    def code(target, flags=""):
        return machine.succeed(f"curl -s -o /dev/null -w '%{{http_code}}' --max-time 3 {flags} '{target}' || true").strip()

    with subtest("the share container is locked down and reaches only the internet"):
        machine.wait_for_unit("docker-share.service")
        machine.wait_until_succeeds("test -S /run/share/api.sock", timeout=60)
        inspect = json.loads(machine.succeed("docker inspect share"))[0]
        settings = inspect["HostConfig"]
        assert settings["ReadonlyRootfs"] and settings["CapDrop"] == ["ALL"] and not settings["PortBindings"], settings
        assert "no-new-privileges" in settings["SecurityOpt"] and inspect["Config"]["User"].startswith("65534:"), inspect
        network = inspect["NetworkSettings"]["Networks"]["share"]
        container, gateway = network["IPAddress"], network["Gateway"]
        inside = f"nsenter -t {inspect['State']['Pid']} -n"
        # Nothing on this machine, though it answers from here.
        assert code(f"http://{ip}/", "-H 'Host: ${host}'") == "200"
        for target in [f"http://{ip}/", f"http://{gateway}/"]:
            assert machine.succeed(f"{inside} curl -s -o /dev/null -w '%{{http_code}}' --max-time 3 {target} || true").strip() == "000", target
        # Nor the tailnet or private networks, also after the firewall reloads.
        subnet = machine.succeed("docker network inspect share -f '{{(index .IPAM.Config 0).Subnet}}'").strip()
        machine.succeed("systemctl reload firewall")
        rules = machine.succeed("iptables -S DOCKER-USER")
        for private in ["100.64.0.0/10", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "169.254.0.0/16"]:
            assert rules.count(f"-s {subnet} -d {private} -j DROP") == 1, rules
        # The API is only for the share group; the origin only for the tunnel.
        assert machine.succeed("setpriv --reuid=12345 --regid=12345 --clear-groups curl -s -o /dev/null -w '%{http_code}' --unix-socket /run/share/api.sock http://share/shares || true") == "000"
        assert code(f"http://{container}:8080/") == "000"

    with subtest("a share serves one version publicly until it's revoked or the service restarts"):
        def tunnels():
            return int(machine.succeed("pgrep -cf '[b]in/cloudflared tunnel' || true").strip())

        def share(id, version, hours=72):
            body = json.dumps({"version": version, "hours": hours})
            url = json.loads(machine.succeed(f"curl -sf {api} {app} --data '{body}' http://127.0.0.1/_api/{id}/shares"))["url"]
            match = re.fullmatch(r"https://(fake-[0-9a-f]{8})\.trycloudflare\.com/([0-9a-f]{32})/.*", url)
            assert match, url
            return match.groups()

        guest = f"http://{container}:8443"
        assert tunnels() == 0, "a tunnel runs without shares"
        # The site's v1: index.html, style.css and 'sub/a page.html'.
        first, token = share(site, 1)
        assert tunnels() == 1
        assert machine.succeed(f"curl -sf {guest}/{token}/").startswith("<h1>Report</h1>")
        assert machine.succeed(f"curl -sf {guest}/{token}/style.css") == "body{}\n"
        assert "sub page" in machine.succeed(f"curl -sf '{guest}/{token}/sub/a%20page.html'")
        headers = machine.succeed(f"curl -sI {guest}/{token}/style.css")
        assert "text/css" in headers and "no-store" in headers and "no-referrer" in headers, headers
        # Only that version's files: not hidden ones, other versions or
        # artifacts, the toolbar's API, uploads, the gallery or the bridge.
        for path in ["/", f"/{'0' * 32}/", f"/{token}/.env", f"/{token}/missing", f"/{site}/@1/", f"/{token}/{notes}/@1/notes.html",
                     "/_api/", "/_upload/", "/_bridge.js", "/_index", f"/_view/{site}/", "/shares"]:
            assert code(guest + path) == "404", (path, code(guest + path))
        assert code(f"{guest}/{token}/../{notes}/@1/notes.html", "--path-as-is") == "404"
        assert code(f"{guest}/{token}/style.css", "-X PUT --data x") == "405"
        # Each share is its own version (notes' v1, not its latest), on the
        # same tunnel.
        hostname, notes_token = share(notes, 1, hours=1)
        assert hostname == first and tunnels() == 1, (hostname, first)
        assert machine.succeed(f"curl -sf {guest}/{notes_token}/notes.html").startswith("one")
        assert code(f"{guest}/{notes_token}/index.html") == "404"
        # Off the tailnet, nobody can list, start or revoke shares.
        assert code(f"http://{ip}/_api/{site}/shares", "-H 'Host: ${host}'") == "401"
        assert code(f"http://{ip}/_api/{site}/shares", f"{api} {app} --data '{{}}'") == "401"
        assert token not in machine.succeed("journalctl --no-pager")

        # Revoking ends a share at once; the last one stops the tunnel.
        listed = json.loads(machine.succeed(f"curl -sf -H 'Host: ${host}' http://127.0.0.1/_api/{site}/shares"))
        assert [s["version"] for s in listed] == [1], listed
        machine.succeed(f"curl -sf {api} {app} --data '{{}}' http://127.0.0.1/_api/{site}/shares/{listed[0]['id']}/revoke")
        assert code(f"{guest}/{token}/") == "404" and tunnels() == 1
        (notes_share,) = json.loads(machine.succeed(f"curl -sf -H 'Host: ${host}' http://127.0.0.1/_api/{notes}/shares"))
        machine.succeed(f"curl -sf {api} {app} --data '{{}}' http://127.0.0.1/_api/{notes}/shares/{notes_share['id']}/revoke")
        machine.wait_until_succeeds("test $(pgrep -cf '[b]in/cloudflared tunnel' || true) = 0", timeout=30)
        assert code(f"{guest}/{notes_token}/notes.html") == "000"

        # The next share gets a new hostname; restarting the service ends it.
        hostname, token = share(site, 1)
        assert hostname != first, hostname
        machine.succeed("systemctl restart docker-share.service")
        machine.wait_until_succeeds(f"curl -sf -H 'Host: ${host}' http://127.0.0.1/_api/{site}/shares | grep -qxF '[]'", timeout=60)
        assert code(f"{guest}/{token}/") == "000"
        assert tunnels() == 0
        # The image has no shell or ls; look at its tmpfs from outside.
        assert machine.succeed("ls -A /proc/$(docker inspect -f '{{.State.Pid}}' share)/root/data").strip() == ""
        machine.succeed(f"python3 ${shareInBrowser} {review} {container} >&2")
        machine.wait_until_succeeds("test $(pgrep -cf '[b]in/cloudflared tunnel' || true) = 0", timeout=30)

    with subtest("versions name their publisher from Tailscale, and the gallery lists them"):
        # Straight to the site from another address, claiming to be loopback:
        # nginx replaces the claim, so tailscaled names the real address's owner.
        direct = "direct-0000aaaa"
        agent = "-H 'Host: ${host}' -H 'Authorization: Bearer ${token}' -H 'X-Real-IP: 127.0.0.1'"
        # Its page is drawn by a module script, which the gallery's preview must run.
        machine.succeed(
            "mkdir -p /tmp/Direct",
            """echo '<title>Direct</title><script type="module" src="app.js"></script>' > /tmp/Direct/index.html""",
            """echo 'document.body.append("drawn by a module")' > /tmp/Direct/app.js""",
            f"curl -sf {agent} --data '{{\"base\":0}}' http://{ip}/_upload/{direct}/versions",
            f"curl -sf {agent} -X PUT --data-binary @/tmp/Direct/index.html http://{ip}/_upload/{direct}/@1/index.html",
            f"curl -sf {agent} -X PUT --data-binary @/tmp/Direct/app.js http://{ip}/_upload/{direct}/@1/app.js",
            f"curl -sf {agent} -X POST http://{ip}/_upload/{direct}/versions/1/commit",
        )
        listing = {a["id"]: a for a in json.loads(machine.succeed("artifact list -json"))}
        assert (listing[direct]["owner"], listing[direct]["machine"], listing[direct]["title"]) == ("bob@example.com", "laptop", "Direct"), listing[direct]
        # Through Agent Vault's router on this machine, which is loopback.
        assert (listing[review]["owner"], listing[review]["machine"], listing[review]["title"]) == ("ada@example.com", "rizos", "Review"), listing[review]
        assert listing[review]["threads"] == {"open": 2, "to_agent": 1}, listing[review]
        machine.succeed(f"python3 ${galleryInBrowser} {site} {notes} {review} {direct} >&2")
        machine.copy_from_vm("/tmp/shots", "")

    with subtest("provisioning can run again"):
        machine.succeed("systemctl restart rustfs-provision.service")
        machine.succeed("systemctl restart artifact-upload.service")
        machine.wait_for_unit("artifact-upload.service")
        publish("/tmp/notes.html", notes)

    # Last, since jumping the clock expires everything uploaded before.
    with subtest("versions expire 180 days after they were published"):
        machine.succeed(
            "mkdir -p /tmp/stale /tmp/fresh",
            "echo stale > /tmp/stale/index.html",
            "echo fresh > /tmp/fresh/index.html",
        )
        stale = publish("/tmp/stale")
        fresh = publish("/tmp/fresh")
        machine.succeed("date -s @$(( $(date +%s) + 179 * 86400 ))")
        raw(f"/{stale}/@1/")
        publish("/tmp/fresh", fresh)
        machine.succeed("date -s @$(( $(date +%s) + 2 * 86400 ))")
        machine.wait_until_succeeds(
            f"test $(curl -s -o /dev/null -w '%{{http_code}}' -H 'Host: ${rawHost}' http://127.0.0.1/{stale}/@1/) = 404",
            timeout=120,
        )
        # Deleted from disk, not just hidden.
        machine.wait_until_succeeds(f"test -e /var/lib/rustfs/artifacts/{fresh}/@2 && test ! -e /var/lib/rustfs/artifacts/{stale}", timeout=120)
        get(f"/{stale}/", expect=404)
        assert stale not in machine.succeed("artifact list")
        body, _, _ = raw(f"/{fresh}/@2/")
        assert body.startswith("fresh"), body
  '';
}
