"""Brings Forgejo in line with services.forgejo.repos (see repos.nix).

With `gitea` set, every repo the Gitea user can see that Forgejo lacks is
migrated first, history and LFS objects included. Then each declared repo is
created if missing (empty, or migrated from `migrate.clone_addr`), gets its
`settings` applied and its missing push mirrors added. Nothing else is
deleted or changed (only what a failed migration of its own left behind), so
repos made in the UI stay as they are. Errors are reported per repo and fail the run at the end.
"""

import json
import sys
import urllib.error
import urllib.parse
import urllib.request


def read(path):
    with open(path) as f:
        return f.read().strip()


class ApiError(RuntimeError):
    def __init__(self, message, code):
        super().__init__(message)
        self.code = code


class Api:
    def __init__(self, url, token):
        self.url = url
        self.token = token

    def __call__(self, method, path, body=None):
        request = urllib.request.Request(
            f"{self.url}/api/v1{path}",
            method=method,
            data=None if body is None else json.dumps(body).encode(),
            headers={
                "Authorization": f"token {self.token}",
                "Content-Type": "application/json",
            },
        )
        try:
            with urllib.request.urlopen(request) as response:
                data = response.read()
        except urllib.error.HTTPError as e:
            raise ApiError(f"{method} {path}: {e.code} {e.read().decode()}", e.code) from None
        return json.loads(data) if data else None

    def exists(self, path):
        try:
            self("GET", path)
        except ApiError as e:
            if e.code == 404:
                return False
            raise
        return True

    def pages(self, path):
        page = 1
        while items := self("GET", f"{path}?limit=50&page={page}"):
            yield from items
            page += 1


def without(attrs, key):
    return {k: v for k, v in attrs.items() if k != key}


def address(url):
    """A remote address as Forgejo lists it, without the user it strips."""
    if "://" not in url:  # user@host:path
        url = "ssh://" + url.replace(":", "/", 1)
    parts = urllib.parse.urlsplit(url)
    host = parts.netloc.rpartition("@")[2]
    return urllib.parse.urlunsplit(parts._replace(netloc=host))


def migrate_repo(forgejo, name, body):
    try:
        forgejo("POST", "/repos/migrate", body)
    except ApiError as e:
        # Forgejo keeps the repo a failed migration made, which would then
        # pass for migrated. It is told apart from one made meanwhile by the
        # source it records; a 409 means the name was taken before it began.
        if e.code != 409 and forgejo.exists(f"/repos/{name}"):
            leftover = forgejo("GET", f"/repos/{name}")
            if address(leftover["original_url"]) == address(body["clone_addr"]):
                forgejo("DELETE", f"/repos/{name}")
        raise


def reconcile(forgejo, name, repo, may_create_empty):
    owner, repo_name = name.split("/")
    settings = repo["settings"]
    if not forgejo.exists(f"/repos/{name}"):
        migrate = repo["migrate"]
        if migrate is None:
            if not may_create_empty:
                raise RuntimeError("not created empty while its Gitea import hasn't run")
            forgejo("POST", f"/admin/users/{owner}/repos", {**settings, "name": repo_name})
        else:
            body = {
                "service": "git",
                "lfs": True,
                **{k: settings[k] for k in ("private", "description") if k in settings},
                **without(migrate, "authTokenFile"),
                "repo_owner": owner,
                "repo_name": repo_name,
            }
            if migrate["authTokenFile"]:
                body["auth_token"] = read(migrate["authTokenFile"])
            migrate_repo(forgejo, name, body)
        print(f"{name}: created")
    if settings:
        forgejo("PATCH", f"/repos/{name}", settings)
    if not repo["pushMirrors"]:
        return
    # Push mirrors can't be edited, so one already pointing at the address is
    # left alone; change the address to replace it.
    existing = {address(m["remote_address"]) for m in forgejo.pages(f"/repos/{name}/push_mirrors")}
    for mirror in repo["pushMirrors"]:
        if address(mirror["remote_address"]) in existing:
            continue
        body = without(mirror, "passwordFile")
        if mirror["passwordFile"]:
            body["remote_password"] = read(mirror["passwordFile"])
        forgejo("POST", f"/repos/{name}/push_mirrors", body)
        print(f"{name}: push mirror to {mirror['remote_address']} added")


def import_gitea(forgejo, config, migrated, attempt):
    gitea = Api(config["url"], read(config["tokenFile"]))
    for source in gitea.pages("/user/repos"):
        name = source["full_name"]
        if name.lower() in migrated or forgejo.exists(f"/repos/{name}"):
            continue
        owner, repo_name = name.split("/")
        body = {
            "service": "git",
            "lfs": True,
            "clone_addr": f"{gitea.url}/{name}.git",
            "auth_token": gitea.token,
            "repo_owner": owner,
            "repo_name": repo_name,
            # Gitea hides a public repo of a private or limited owner.
            "private": source["private"] or source["owner"]["visibility"] != "public",
            "description": source["description"],
        }
        if attempt(name, lambda: migrate_repo(forgejo, name, body)):
            note = f", was a pull mirror of {source['original_url']}" if source["mirror"] else ""
            print(f"{name}: imported from Gitea{note}")


def main():
    with open(sys.argv[1]) as f:
        config = json.load(f)
    forgejo = Api(config["url"], read(config["tokenFile"]))
    failed = []

    def attempt(name, action):
        try:
            action()
            return True
        except Exception as e:
            print(f"{name}: {e}", file=sys.stderr)
            failed.append(name)
            return False

    # Imported first, so a repo declared only for its settings gets Gitea's
    # history rather than being created empty; one declared with `migrate`
    # comes from there instead.
    # Until it has gone through, an empty repo could take the place of one
    # Gitea has, so none is created.
    if config["gitea"]:
        # Forgejo's names ignore case.
        migrated = {name.lower() for name, repo in config["repos"].items() if repo["migrate"] is not None}
        attempt("gitea import", lambda: import_gitea(forgejo, config["gitea"], migrated, attempt))
    not_imported = {name.lower() for name in failed}
    for name, repo in config["repos"].items():
        may_create_empty = not {"gitea import", name.lower()} & not_imported
        attempt(name, lambda: reconcile(forgejo, name, repo, may_create_empty))
    if failed:
        sys.exit(f"failed: {', '.join(failed)}")


main()
