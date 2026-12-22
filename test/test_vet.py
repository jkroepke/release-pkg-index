"""Tests of the package checks: scripts/verify-package.py on .deb and .rpm packages built
here, and scripts/build.sh against a fake releases API that serves them.

    python3 -m unittest discover -s test

The packages come from dpkg-deb, rpmbuild and rpmsign, signed with a key of the key file
or a foreign key, or not at all. The build tests need what the action installs
(apt-ftparchive, createrepo_c, rpm); the tests that need a missing tool are skipped.
"""

import contextlib
import http.server
import io
import json
import os
import pathlib
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
VERIFY = ROOT / "scripts" / "verify-package.py"
BUILD = ROOT / "scripts" / "build.sh"
INDEX_PAGE = ROOT / "scripts" / "index-page.py"
RPM_PACKAGES = ROOT / "scripts" / "rpm-packages.py"
HAVE_DEB = all(shutil.which(t) for t in ("dpkg-deb", "apt-ftparchive"))
HAVE_RPM = all(shutil.which(t) for t in ("rpmbuild", "rpmsign"))
HAVE_BUILD = HAVE_RPM and all(shutil.which(t) for t in ("apt-ftparchive", "createrepo_c",
                                                        "mergerepo_c"))


def run(*args, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kwargs)


class Keys:
    """A key of the key file and a foreign one, in a GNUPGHOME of their own."""

    def __init__(self, work):
        self.home = work / "gnupg"
        self.home.mkdir(mode=0o700)
        self.env = {**os.environ, "GNUPGHOME": str(self.home)}
        self.fingerprints = {}
        for name in ("good", "foreign"):
            out = run("gpg", "--batch", "--status-fd", "1", "--passphrase", "",
                      "--quick-gen-key", f"test {name}", "rsa2048", "sign", "1d", env=self.env)
            self.fingerprints[name] = next(line.split()[3] for line in out.stdout.splitlines()
                                           if line.startswith("[GNUPG:] KEY_CREATED"))
        self.file = work / "keys.asc"
        self.file.write_text(self.export("good"))
        self.keyring = work / "keys.gpg"
        self.keyring.write_bytes(subprocess.run(
            ["gpg", "--batch", "--export", self.fingerprints["good"]],
            check=True, capture_output=True, env=self.env).stdout)

    def export(self, *names):
        return run("gpg", "--batch", "--armor", "--export",
                   *(self.fingerprints[n] for n in names), env=self.env).stdout

    def sign(self, name, data):
        return subprocess.run(
            ["gpg", "--batch", "--armor", "--detach-sign", "--local-user",
             self.fingerprints[name], "-o", "-"],
            input=data, check=True, capture_output=True, env=self.env).stdout


def ar_append(path, name, data):
    """Appends a member to an ar archive, as nfpm adds _gpgorigin."""
    header = f"{name:<16}{0:<12}{0:<6}{0:<6}{'100644':<8}{len(data):<10}`\n".encode()
    with open(path, "ab") as f:
        f.write(header + data + (b"\n" if len(data) % 2 else b""))


def ar_bodies(path):
    data = path.read_bytes()
    pos, bodies = 8, []
    while pos < len(data):
        size = int(data[pos + 48:pos + 58])
        bodies.append(data[pos + 60:pos + 60 + size])
        pos += 60 + size + size % 2
    return bodies


def make_deb(out, keys, name, version, signer):
    """A .deb of package <name>; signer: a key name, or None for none."""
    root = out.parent / f"{name}-deb"
    (root / "DEBIAN").mkdir(parents=True)
    (root / "usr/share/doc" / name).mkdir(parents=True)
    (root / "usr/share/doc" / name / "README").write_text(f"{name}\n")
    (root / "DEBIAN/control").write_text(
        f"Package: {name}\nVersion: {version}\nArchitecture: all\n"
        f"Maintainer: test <test@example.invalid>\nDescription: {name}\n")
    path = out / f"{name}_{version}_all.deb"
    run("dpkg-deb", "--root-owner-group", "--build", str(root), str(path))
    shutil.rmtree(root)
    if signer:
        ar_append(path, "_gpgorigin", keys.sign(signer, b"".join(ar_bodies(path)[:3])))
    return path


def control_tar(*packages, fields=""):
    """An uncompressed control.tar with one control file per (name, version)."""
    out = io.BytesIO()
    with tarfile.open(fileobj=out, mode="w") as tar:
        for name, version in packages:
            control = (f"Package: {name}\nVersion: {version}\nArchitecture: all\n"
                       f"Maintainer: test <test@example.invalid>\nDescription: {name}\n"
                       f"{fields}").encode()
            info = tarfile.TarInfo("./control")
            info.size = len(control)
            tar.addfile(info, io.BytesIO(control))
    return out.getvalue()


def with_control(path, control):
    """Replaces control.tar of the .deb <path>, unsigned."""
    data = path.read_bytes()
    bodies = ar_bodies(path)
    data_name = re.search(rb"data\.tar\S*", data).group().decode()
    path.write_bytes(b"!<arch>\n")
    for name, body in (("debian-binary", bodies[0]), ("control.tar", control),
                       (data_name, bodies[2])):
        ar_append(path, name, body)
    return path


def make_rpm(out, keys, name, version, signer):
    """A noarch .rpm of package <name>, signed by rpmsign or not."""
    top = out.parent / f"{name}-rpmbuild"
    spec = top / f"{name}.spec"
    top.mkdir()
    spec.write_text(
        f"Name: {name}\nVersion: {version}\nRelease: 1\nSummary: {name}\nLicense: MIT\n"
        f"BuildArch: noarch\n%description\n{name}\n%install\n"
        f"mkdir -p %{{buildroot}}/usr/share/doc/{name}\n"
        f"echo {name} > %{{buildroot}}/usr/share/doc/{name}/README\n"
        f"%files\n/usr/share/doc/{name}/README\n")
    run("rpmbuild", "--quiet", "-bb", "--define", f"_topdir {top}", str(spec))
    built = next((top / "RPMS" / "noarch").glob("*.rpm"))
    path = out / built.name
    shutil.move(built, path)
    shutil.rmtree(top)
    if signer:
        run("rpmsign", "--addsign", "--define", f"_gpg_name {keys.fingerprints[signer]}",
            "--define", f"_gpg_path {keys.home}", str(path), env=keys.env)
    return path


def verify(path, keyring=None):
    args = [sys.executable, "-I", str(VERIFY), str(path)] + ([str(keyring)] if keyring else [])
    return subprocess.run(args, capture_output=True, text=True, check=False)


class VerifyPackageTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.work = pathlib.Path(cls.tmp.name)
        cls.keys = Keys(cls.work)
        cls.out = cls.work / "out"
        cls.out.mkdir()

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def check(self, path, code, reason=""):
        result = verify(path, self.keys.keyring)
        self.assertEqual(result.returncode, code, result.stderr)
        self.assertIn(reason, result.stderr)
        return result

    def tamper(self, path):
        """A copy with the last byte of the package's data changed."""
        copy = path.with_name("tampered-" + path.name)
        data = bytearray(path.read_bytes())
        if path.suffix == ".deb":
            # In data.tar, the third member.
            bodies = ar_bodies(path)
            end = data.index(bodies[2]) + len(bodies[2]) - 1
        else:
            end = len(data) - 1
        data[end] ^= 0xFF
        copy.write_bytes(data)
        return copy

    @unittest.skipUnless(HAVE_DEB, "dpkg-deb or apt-ftparchive is missing")
    def test_deb(self):
        signed = make_deb(self.out, self.keys, "signed", "1.0", "good")
        result = self.check(signed, 0)
        self.assertEqual(result.stdout, "signed\n")
        # Without a keyring only the name.
        self.assertEqual(verify(signed).stdout, "signed\n")
        self.check(make_deb(self.out, self.keys, "unsigned", "1.0", None), 1, "not signed")
        self.check(make_deb(self.out, self.keys, "foreign", "1.0", "foreign"), 1,
                   "not signed by a key of the key file")
        self.check(self.tamper(signed), 1, "not signed by a key of the key file")

    @unittest.skipUnless(HAVE_DEB, "dpkg-deb or apt-ftparchive is missing")
    def test_revoked_key(self):
        # Keys of its own: the other tests sign with the shared ones.
        work = self.work / "revoked"
        work.mkdir()
        keys = Keys(work)
        path = make_deb(work, keys, "revoked", "1.0", "good")
        fingerprint = keys.fingerprints["good"]

        def export():
            keyring = work / "export.gpg"
            keyring.write_bytes(subprocess.run(
                ["gpg", "--batch", "--export", fingerprint], check=True, capture_output=True,
                env=keys.env).stdout)
            return keyring

        self.assertEqual(verify(path, export()).returncode, 0)
        # gpg puts a colon before the certificate, against an accidental import.
        revocation = keys.home / "openpgp-revocs.d" / f"{fingerprint}.rev"
        run("gpg", "--batch", "--import", env=keys.env,
            input=revocation.read_text().replace(":-----BEGIN", "-----BEGIN"))
        result = verify(path, export())
        self.assertEqual(result.returncode, 1)
        self.assertIn("not signed by a key of the key file", result.stderr)

    @unittest.skipUnless(HAVE_DEB, "dpkg-deb or apt-ftparchive is missing")
    def test_deb_appended_control(self):
        """apt reads a control.tar behind the signature, which stays valid."""
        path = make_deb(self.out, self.keys, "appended", "1.0", "good")
        self.check(path, 0)
        ar_append(path, "control.tar", control_tar(("openssl", "99:1")))
        self.check(path, 1, "unexpected ar member 'control.tar'")

    @unittest.skipUnless(HAVE_DEB, "dpkg-deb or apt-ftparchive is missing")
    def test_deb_name(self):
        """The name is the one that dpkg installs and the index lists."""
        path = with_control(make_deb(self.out, self.keys, "twice", "1.0", None),
                            control_tar(("twice", "1.0"), ("openssl", "99:1")))
        self.assertEqual(verify(path).stdout, "openssl\n")
        path = with_control(make_deb(self.out, self.keys, "field", "1.0", None),
                            control_tar(("field", "1.0"), fields="Package: openssl\n"))
        result = verify(path)
        self.assertEqual((result.returncode, result.stdout), (1, ""))

    @unittest.skipUnless(HAVE_RPM, "rpmbuild and rpmsign are missing")
    def test_rpm_duplicate_tag(self):
        path = make_rpm(self.out, self.keys, "duplicate-rpm", "1.0", "good")
        data = bytearray(path.read_bytes())
        count, size = struct.unpack(">II", data[104:112])
        start = 112 + 16 * count + size
        start += -start % 8
        # The second entry behind the region tag takes the tag of the first one.
        data[start + 48:start + 52] = data[start + 32:start + 36]
        path.write_bytes(data)
        self.check(path, 1, "appears twice")

    @unittest.skipUnless(HAVE_RPM, "rpmbuild and rpmsign are missing")
    def test_rpm(self):
        signed = make_rpm(self.out, self.keys, "signed-rpm", "1.0", "good")
        self.assertEqual(self.check(signed, 0).stdout, "signed-rpm\n")
        self.check(make_rpm(self.out, self.keys, "unsigned-rpm", "1.0", None), 1, "not signed")
        self.check(make_rpm(self.out, self.keys, "foreign-rpm", "1.0", "foreign"), 1,
                   "not signed by a key of the key file")
        # The header signature verifies, the payload does not match its digest.
        self.check(self.tamper(signed), 1, "payload does not match")

    def test_not_a_package(self):
        junk = self.out / "junk.deb"
        junk.write_bytes(b"!<arch>\nnot really")
        self.check(junk, 1, "broken ar archive")
        junk = self.out / "junk.rpm"
        junk.write_bytes(b"\xed\xab\xee\xdb" + bytes(200))
        self.check(junk, 1, "broken RPM header")


class IndexPageTest(unittest.TestCase):
    def page(self, files, **env):
        """The page of a site with these files."""
        with tempfile.TemporaryDirectory() as tmp:
            for name, content in files.items():
                path = pathlib.Path(tmp) / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(content)
            run(sys.executable, "-I", str(INDEX_PAGE), tmp,
                env={**os.environ, "REPOSITORIES": "example/tool",
                     "GITHUB_REPOSITORY": "example/packages", "APK_KEY_NAME": "example.rsa.pub",
                     **env})
            return (pathlib.Path(tmp) / "index.html").read_text()

    def test_packages(self):
        """Only packages of the indices, and in a command only one that its format has."""
        for base, env in (("tool", {}), ("tools/tool", {"NAME": "tools"})):
            repo = base.split("/")[0]
            with self.subTest(base):
                page = self.page({
                    f"apt/{repo}.sources": "",
                    f"apt/{repo}/releases/v1.Packages": "Package: tool-deb\n",
                    f"apk/{repo}.list": "",
                    f"apk/{base}/packages.txt":
                        "1 tool 1.0.0 x86_64\n2 left-out 1.0.0 x86_64\n3 also 1.0.0 aarch64\n",
                    f"apk/{base}/x86_64/packages.txt": "1\n",
                    f"apk/{base}/aarch64/packages.txt": "3\n",
                }, **env)
                self.assertNotIn("left-out", page)
                self.assertIn("sudo apt install tool-deb<", page)
                self.assertIn("apk add also<", page)
                self.assertIn("<code>also</code>, <code>tool</code>, <code>tool-deb</code>", page)


class ApkPlanTest(unittest.TestCase):
    """The allowed names in scripts/apk-plan.py, which build.sh passes as ALLOWED_NAMES."""

    def test_allowed_names(self):
        with tempfile.TemporaryDirectory() as tmp:
            assets = pathlib.Path(tmp) / "assets.txt"
            assets.write_text(
                "v1.0.0 tool_1.0.0_x86_64.apk https://example.invalid/a 1 10\n"
                "v1.0.0 openssl_1.0.0_x86_64.apk https://example.invalid/b 2 10\n")
            packages = pathlib.Path(tmp) / "packages.txt"
            packages.write_text("1 tool 1.0.0 x86_64\n2 openssl 1.0.0 x86_64\n")
            script = ROOT / "scripts" / "apk-plan.py"
            for allowed, kept in (("", {"1", "2"}), ("tool*", {"1"}), ("tool openssl", {"1", "2"})):
                with self.subTest(allowed=allowed):
                    result = subprocess.run(
                        [sys.executable, "-I", str(script), str(assets), str(packages),
                         "https://example.invalid", "example/tool"],
                        env={**os.environ, "ALLOWED_NAMES": allowed}, capture_output=True,
                        text=True, check=True)
                    self.assertEqual({line.split()[2] for line in result.stdout.splitlines()
                                      if line.startswith("pkg ")}, kept)
                    self.assertEqual("openssl is not one of the names" in result.stderr,
                                     "2" not in kept)


    def test_nothing_left(self):
        with tempfile.TemporaryDirectory() as tmp:
            assets = pathlib.Path(tmp) / "assets.txt"
            assets.write_text("v1.0.0 tool_1.0.0_x86_64.apk https://example.invalid/a 1 10\n")
            packages = pathlib.Path(tmp) / "packages.txt"
            packages.write_text("1 tool 1.0.0 x86_64\n")
            result = subprocess.run(
                [sys.executable, "-I", str(ROOT / "scripts" / "apk-plan.py"), str(assets),
                 str(packages), "https://example.invalid", "example/tool"],
                env={**os.environ, "ALLOWED_NAMES": "tol"}, capture_output=True, text=True,
                check=False)
            self.assertEqual(result.returncode, 1)
            self.assertIn("left out every .apk package", result.stderr)


def have_docker():
    if shutil.which("docker") is None:
        return False
    return subprocess.run(["docker", "info"], capture_output=True, check=False).returncode == 0


@unittest.skipUnless(have_docker(), "docker is missing")
class ApkIndexTest(unittest.TestCase):
    """scripts/apk-index.sh on packages from apk mkpkg."""

    def test_name_in_description(self):
        """A description line that looks like the name field is not the name."""
        image = re.search(r"^  apk-image:.*?default: (\S+)", (ROOT / "action.yml").read_text(),
                          re.MULTILINE | re.DOTALL).group(1)
        with tempfile.TemporaryDirectory() as tmp:
            work = pathlib.Path(tmp)
            files = work / "files"
            files.mkdir()
            script = ("mkdir -p /root/pkg/etc && echo x >/root/pkg/etc/x && cd /files && "
                      'for p in tool openssl; do apk mkpkg -I "name:$p" -I version:1.0.0 '
                      '-I arch:x86_64 -I "description:x\n- name: tool\n  - name: tool\n" '
                      '-F /root/pkg -o "$p.apk"; done; chmod 644 *.apk')
            run("docker", "run", "--rm", "--network", "none", "-v", f"{files}:/files", image,
                "sh", "-euc", script)
            # Both carry the file name of tool, as an attacker would upload openssl.
            real = files / "tool_1.0.0_x86_64.apk"
            (files / "tool.apk").rename(real)
            fake = files / "fake" / "tool_1.0.0_x86_64.apk"
            fake.parent.mkdir()
            shutil.copy(files / "openssl.apk", fake)
            server = Releases({"example/tool": {"v1.0.0": [real]},
                               "example/fake": {"v1.0.0": [fake]}})
            threading.Thread(target=server.serve_forever, daemon=True).start()
            self.addCleanup(server.server_close)
            self.addCleanup(server.shutdown)
            run("openssl", "genrsa", "-out", str(work / "key.rsa"), "2048")
            site = work / "site"
            site.mkdir()
            for repo, path, code in (("tool", real, 0), ("fake", fake, 1)):
                with self.subTest(repo):
                    assets = work / f"{repo}.txt"
                    name = path.name
                    assets.write_text(
                        f"v1.0.0 {name} {server.url}/example/{repo}/releases/download/v1.0.0/"
                        f"{name} 1 {path.stat().st_size}\n")
                    result = subprocess.run(
                        ["bash", str(ROOT / "scripts" / "apk-index.sh"), str(site), repo,
                         f"example/{repo}", str(assets)],
                        env={**os.environ, "APK_KEY": str(work / "key.rsa"),
                             "APK_KEY_NAME": "test.rsa.pub", "APK_IMAGE": image,
                             "PAGES_URL": "https://example.invalid", "ALLOWED_NAMES": "tool",
                             "GITHUB_SERVER_URL": server.url, "no_proxy": "127.0.0.1",
                             "NO_PROXY": "127.0.0.1"},
                        capture_output=True, text=True, check=False)
                    output = result.stdout + result.stderr
                    self.assertEqual(result.returncode, code, output)
                    self.assertEqual((site / f"apk/{repo}/x86_64/Packages.adb").exists(),
                                     code == 0, output)
                    if code:
                        self.assertIn("the package openssl is not one of the names", output)


class Releases(http.server.ThreadingHTTPServer):
    """The releases API of GitHub for the repositories in <releases>: {owner/repo:
    {tag: [path]}}, and the downloads of their assets, which it counts."""

    def __init__(self, releases):
        super().__init__(("127.0.0.1", 0), ReleasesHandler)
        self.releases = releases
        self.downloads = []

    @property
    def url(self):
        return f"http://127.0.0.1:{self.server_address[1]}"


class ReleasesHandler(http.server.BaseHTTPRequestHandler):
    server: Releases

    def log_message(self, *args):
        pass

    def send(self, data, kind):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        path, _, query = self.path.partition("?")
        for repo, tags in self.server.releases.items():
            if path == f"/repos/{repo}/releases":
                body = []
                if "&page=1" in f"&{query}":
                    body = [{
                        "tag_name": tag, "draft": False, "prerelease": False,
                        "assets": [{
                            "name": p.name, "state": "uploaded", "size": p.stat().st_size,
                            # A new file is a new upload.
                            "id": p.stat().st_ino * 1000 + p.stat().st_mtime_ns % 1000,
                            "browser_download_url":
                                f"{self.server.url}/{repo}/releases/download/{tag}/{p.name}",
                        } for p in files],
                    } for tag, files in tags.items()]
                return self.send(json.dumps(body).encode(), "application/json")
            for tag, files in tags.items():
                for p in files:
                    if path == f"/{repo}/releases/download/{tag}/{p.name}":
                        self.server.downloads.append(p.name)
                        return self.send(p.read_bytes(), "application/octet-stream")
        self.send_error(404)


@unittest.skipUnless(HAVE_BUILD, "apt-ftparchive, createrepo_c, rpmbuild or rpmsign is missing")
class BuildTest(unittest.TestCase):
    """build.sh, run after run on one site as the action does, with the packages of the
    release v1.0.0 of example/tool: tool and openssl signed with the key of the key file,
    tool-unsigned without a signature and tool-foreign with another key, each as .deb and
    .rpm."""

    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        cls.work = pathlib.Path(cls.tmp.name)
        cls.keys = Keys(cls.work)
        out = cls.work / "release"
        out.mkdir()
        files = []
        for name, signer in (("tool", "good"), ("openssl", "good"), ("tool-unsigned", None),
                             ("tool-foreign", "foreign")):
            files.append(make_deb(out, cls.keys, name, "1.0.0", signer))
            files.append(make_rpm(out, cls.keys, name, "1.0.0", signer))
        cls.server = Releases({"example/tool": {"v1.0.0": files}})
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.site = cls.work / "site"
        cls.site.mkdir()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()
        cls.tmp.cleanup()

    def build(self, repositories="example/tool", check=True, **env):
        """Runs build.sh and returns its output; the packages of the APT and the RPM
        index, as sets of names, are in self.deb and self.rpm."""
        self.server.downloads.clear()
        env = {
            **{k: v for k, v in os.environ.items() if not k.startswith("GITHUB_")},
            "GNUPGHOME": str(self.keys.home),
            "REPOSITORIES": repositories,
            "GITHUB_REPOSITORY": "example/packages",
            "GITHUB_API_URL": self.server.url,
            "GITHUB_SERVER_URL": self.server.url,
            "PUBLIC_KEY": str(self.keys.file),
            "FORMATS": "apt rpm",
            "no_proxy": "127.0.0.1",
            "NO_PROXY": "127.0.0.1",
            **env,
        }
        result = subprocess.run(["bash", str(BUILD), str(self.site)], env=env, text=True,
                                capture_output=True, check=False)
        output = result.stdout + result.stderr
        if not check:
            return result.returncode, output
        self.assertEqual(result.returncode, 0, output)
        packages = (self.site / "apt/tool/Packages").read_text()
        self.deb = {line.split()[1] for line in packages.splitlines()
                    if line.startswith("Package:")}
        rpms = run(sys.executable, "-I", str(RPM_PACKAGES), str(self.site / "rpm/tool/repodata"))
        self.rpm = {line.split()[0] for line in rpms.stdout.splitlines()}
        return output

    def test_runs(self):
        verify = {"VERIFY_PACKAGES": "true", "PACKAGE_KEYS": str(self.keys.file)}
        everything = {"tool", "openssl", "tool-unsigned", "tool-foreign"}

        with self.subTest("without the checks every package, but unsigned RPMs"):
            self.build()
            self.assertEqual(self.deb, everything)
            self.assertEqual(self.rpm, everything - {"tool-unsigned"})

        with self.subTest("verify-package-signatures: only the key file's signatures"):
            # The cache of the release was built without the check: it does not count.
            output = self.build(**verify)
            self.assertEqual(self.deb, {"tool", "openssl"})
            self.assertEqual(self.rpm, {"tool", "openssl"})
            for name in ("tool-unsigned_1.0.0_all.deb", "tool-unsigned-1.0.0-1.noarch.rpm"):
                self.assertIn(f"::warning::tool v1.0.0: {name}: not signed, leaving it out "
                              "(verify-package-signatures)", output)
            for name in ("tool-foreign_1.0.0_all.deb", "tool-foreign-1.0.0-1.noarch.rpm"):
                self.assertIn(f"::warning::tool v1.0.0: {name}: not signed by a key of the key "
                              "file, leaving it out (verify-package-signatures)", output)

        with self.subTest("allowed names: openssl is not one of them"):
            output = self.build("example/tool: tool, tool-*", **verify)
            self.assertEqual(self.deb, {"tool"})
            self.assertEqual(self.rpm, {"tool"})
            self.assertIn("::warning::tool v1.0.0: openssl_1.0.0_all.deb is the package openssl, "
                          "which is not one of the names example/tool may contribute (tool, "
                          "tool-*), leaving it out", output)

        with self.subTest("unchanged: nothing downloaded"):
            output = self.build("example/tool:tool,tool-*", **verify)
            self.assertIn("tool: unchanged", output)
            self.assertEqual(self.server.downloads, [])

        with self.subTest("a new key file: the packages are checked again"):
            (self.work / "both.asc").write_text(self.keys.export("good", "foreign"))
            self.build("example/tool:tool,tool-*", VERIFY_PACKAGES="true",
                       PACKAGE_KEYS=str(self.work / "both.asc"))
            self.assertEqual(self.deb, {"tool", "tool-foreign"})
            self.assertEqual(self.rpm, {"tool", "tool-foreign"})

        with self.subTest("without the checks again: every package is back"):
            self.build()
            self.assertEqual(self.deb, everything)

    def test_nothing_left(self):
        """A run whose checks leave out every package of a format fails."""
        unsigned = self.work / "unsigned"
        unsigned.mkdir()
        self.server.releases["example/mixed"] = {"v1.0.0": [
            make_deb(unsigned, self.keys, "mixed", "1.0.0", None),
            make_rpm(unsigned, self.keys, "mixed", "1.0.0", "good")]}
        verify = {"VERIFY_PACKAGES": "true", "PACKAGE_KEYS": str(self.keys.file)}
        for repositories, formats, env, ext in (
            ("example/mixed", "apt rpm", verify, "deb"),
            ("example/mixed: mixde", "apt", {}, "deb"),
            ("example/mixed: mixde", "rpm", {}, "rpm"),
        ):
            with self.subTest(repositories=repositories, formats=formats):
                code, output = self.build(repositories, check=False, FORMATS=formats, **env)
                self.assertNotEqual(code, 0)
                self.assertIn("::error::example/mixed: the package checks left out every "
                              f".{ext} package", output)
        code, output = self.build("example/mixed", check=False, FORMATS="rpm", **verify)
        self.assertEqual(code, 0, output)

    def test_settings(self):
        for repositories, message in (
            ("example/tool: a/b/c", "a/b/c is not an owner/repo entry"),
            ("tool example/tool", "tool is not an owner/repo entry"),
            ("example/tool:", "example/tool: no package names after the colon"),
            ("example/tool:to?l", "example/tool: to?l is not a package name"),
        ):
            with self.subTest(repositories):
                code, output = self.build(repositories, check=False)
                self.assertNotEqual(code, 0)
                self.assertIn(f"::error::{message}", output)
        code, output = self.build(check=False, VERIFY_PACKAGES="true")
        self.assertNotEqual(code, 0)
        self.assertIn("::error::verify-package-signatures needs public-key-file", output)


if __name__ == "__main__":
    with contextlib.suppress(KeyboardInterrupt):
        unittest.main()
