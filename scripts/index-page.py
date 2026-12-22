"""Writes <site>/index.html: install instructions for every repository on the site, for
the formats it has indices of.

    index-page.py <site>

Environment: REPOSITORIES, NAME (optional), GITHUB_REPOSITORY, PAGES_URL,
GPG_FINGERPRINT (optional), APK_KEY_NAME (optional).
"""

import glob
import html
import os
import re
import subprocess
import sys

site = sys.argv[1]
# owner/repo entries; an entry with a colon is followed by package names, which have no
# slash, see scripts/build.sh.
repositories = [e.split(":", 1)[0] for e in os.environ["REPOSITORIES"].split() if "/" in e]
# The repositories on the site and the GitHub repositories of each: one per entry, or
# NAME for all of them.
merge_name = os.environ.get("NAME", "")
if merge_name:
    groups = [(merge_name, repositories)]
else:
    groups = [(repo.split("/", 1)[1], [repo]) for repo in repositories]
publisher = os.environ["GITHUB_REPOSITORY"]
owner, name = publisher.split("/", 1)
default = f"https://{owner.lower()}.github.io"
if name.lower() != f"{owner.lower()}.github.io":
    default += f"/{name}"
pages = os.environ.get("PAGES_URL") or default
pages = pages.rstrip("/")
fingerprint = os.environ.get("GPG_FINGERPRINT", "")
apk_key = os.environ.get("APK_KEY_NAME", "")
server = os.environ.get("GITHUB_SERVER_URL", "https://github.com").rstrip("/")
project = "https://github.com/jkroepke/release-pkg-index"
script_dir = os.path.dirname(os.path.abspath(__file__))

e = html.escape


def packages(repo_id):
    """The package names in the APT, RPM and apk index of a repository, sorted."""
    names = {"apt": set(), "rpm": set(), "apk": set()}
    for path in (glob.glob(f"{site}/apt/{repo_id}/releases/*.Packages")
                 + glob.glob(f"{site}/apt/{repo_id}/sources/*/*.Packages")):
        with open(path) as f:
            names["apt"].update(re.findall(r"^Package: (\S+)$", f.read(), re.MULTILINE))
    repodata = f"{site}/rpm/{repo_id}/repodata"
    if os.path.exists(f"{repodata}/repomd.xml"):
        out = subprocess.run([sys.executable, "-I", f"{script_dir}/rpm-packages.py", repodata],
                             capture_output=True, text=True, check=True).stdout
        names["rpm"].update(line.split()[0] for line in out.splitlines() if line.strip())
    # packages.txt has every asset, also the ones left out of the index; the one of each
    # architecture has the asset IDs in its index.
    for directory in (f"{site}/apk/{repo_id}", *glob.glob(f"{site}/apk/{repo_id}/*/")):
        ids = set()
        for path in glob.glob(f"{directory}/*/packages.txt"):
            with open(path) as f:
                ids.update(line.strip() for line in f)
        if ids and os.path.exists(f"{directory}/packages.txt"):
            with open(f"{directory}/packages.txt") as f:
                rows = [line.split() for line in f if line.strip()]
            names["apk"].update(row[1] for row in rows if row[0] in ids)
    return {kind: sorted(found) for kind, found in names.items()}


def block(title, note, commands):
    return (f"<h3>{e(title)}</h3>\n" + (f"<p>{note}</p>\n" if note else "")
            + f"<pre><code>{e(commands)}</code></pre>\n")


sections = []
formats = set()
for repo_id, repos in groups:
    by_format = packages(repo_id)
    pkgs = sorted(set().union(*by_format.values()))
    # The install commands name a package that the format has.
    pkg = {kind: found[0] if found else repo_id for kind, found in by_format.items()}
    parts = []
    if os.path.exists(f"{site}/apt/{repo_id}.sources"):
        formats.add("apt")
        parts.append(block(
            "Debian and Ubuntu", "Debian 12, Ubuntu 22.04 and newer.",
            f"curl -fsSL {pages}/apt/{repo_id}.sources |\n"
            f"  sudo tee /etc/apt/sources.list.d/{repo_id}.sources\n"
            f"sudo apt update\n"
            f"sudo apt install {pkg['apt']}"))
    if os.path.exists(f"{site}/rpm/{repo_id}.repo"):
        formats.add("rpm")
        parts.append(block(
            "Fedora, RHEL and compatible", None,
            f"sudo curl -fsSL -o /etc/yum.repos.d/{repo_id}.repo \\\n"
            f"  {pages}/rpm/{repo_id}.repo\n"
            f"sudo dnf install {pkg['rpm']}"))
        parts.append(block(
            "openSUSE", None,
            f"sudo zypper addrepo \\\n  {pages}/rpm/{repo_id}.repo\n"
            f"sudo zypper install {pkg['rpm']}"))
    if os.path.exists(f"{site}/apk/{repo_id}.list") and apk_key:
        formats.add("apk")
        parts.append(block(
            "Alpine", "Alpine 3.23 and newer, as root.",
            f"wget -O /etc/apk/keys/{apk_key} \\\n  {pages}/apk/{apk_key}\n"
            f"wget -O /etc/apk/repositories.d/{repo_id}.list \\\n  {pages}/apk/{repo_id}.list\n"
            f"apk add {pkg['apk']}"))
    if not parts:
        continue
    also = ""
    if len(pkgs) > 1:
        also = (" Packages: " + ", ".join(f"<code>{e(p)}</code>" for p in pkgs) + ".")
    links = [f'<a href="{e(server)}/{e(repo)}">{e(repo)}</a>' for repo in repos]
    if len(repos) == 1:
        heading = f'<a href="{e(server)}/{e(repos[0])}">{e(repo_id)}</a>'
        sources = f"{links[0]} stays installable; the packages download from its"
    else:
        heading = e(repo_id)
        sources = (", ".join(links[:-1]) + " and " + links[-1]
                   + " stays installable; the packages download from their")
    sections.append(
        f'<section id="{e(repo_id)}">\n<h2>{heading}</h2>\n'
        f"<p>Every release of {sources} GitHub releases.{also}</p>\n"
        + "".join(parts) + "</section>\n")

title = f"{groups[0][0] if len(groups) == 1 else owner} packages"

kinds = [k for k in ("APT", "RPM", "apk") if k.lower() in formats]
lead = "Signed " + (", ".join(kinds[:-1]) + " and " + kinds[-1] if len(kinds) > 1 else "".join(kinds))
lead += " repositories for every release. Older versions: " + ", ".join(
    f"<code>{c}</code>" for f, cs in (("apt", ["apt list -a"]),
                                     ("rpm", ["dnf list --showduplicates", "zypper search -s"]),
                                     ("apk", ["apk search -a"]))
    if f in formats for c in cs) + "."

keys = ['<a href="gpg.asc">gpg.asc</a>']
if fingerprint:
    pretty = " ".join(fingerprint[i:i + 4] for i in range(0, len(fingerprint), 4))
    keys[0] += f" (<code>{e(pretty)}</code>)"
if "apk" in formats:
    keys.append(f'<a href="apk/{e(apk_key)}">apk/{e(apk_key)}</a> for apk')

page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta name="generator" content="release-pkg-index">
<title>{e(title)}</title>
<style>
  :root {{ color-scheme: light dark; --fg: #1f2328; --muted: #59636e; --bg: #fff; --code: #f6f8fa; --line: #d1d9e0; --link: #0969da; }}
  @media (prefers-color-scheme: dark) {{
    :root {{ --fg: #e6edf3; --muted: #9198a1; --bg: #0d1117; --code: #151b23; --line: #3d444d; --link: #4493f8; }}
  }}
  body {{ margin: 0; background: var(--bg); color: var(--fg); font: 16px/1.55 system-ui, -apple-system, "Segoe UI", sans-serif; }}
  main, footer {{ max-width: 46rem; margin: 0 auto; padding: 0 1rem; }}
  main {{ padding-top: 2.5rem; }}
  h1 {{ font-size: 1.75rem; margin: 0 0 .25rem; }}
  h2 {{ font-size: 1.3rem; margin: 2.5rem 0 .5rem; padding-bottom: .3rem; border-bottom: 1px solid var(--line); }}
  h3 {{ font-size: 1rem; margin: 1.5rem 0 .4rem; }}
  p {{ margin: .4rem 0; }}
  .lead {{ color: var(--muted); margin-bottom: 0; }}
  a {{ color: var(--link); text-decoration: none; }}
  a:hover {{ text-decoration: underline; }}
  code {{ font: .9em/1.5 ui-monospace, SFMono-Regular, Menlo, Consolas, monospace; }}
  pre {{ background: var(--code); border: 1px solid var(--line); border-radius: 6px; padding: .75rem 1rem; overflow-x: auto; margin: .4rem 0; }}
  .lead code {{ white-space: nowrap; }}
  .cmd {{ background: var(--code); border: 1px solid var(--line); border-radius: 6px; margin: .4rem 0; }}
  .cmd pre {{ border: 0; margin: 0; padding-top: 0; }}
  .cmd .bar {{ display: flex; justify-content: flex-end; padding: .4rem .45rem 0; }}
  .cmd button {{ font: .8rem system-ui, sans-serif; color: var(--fg); background: var(--bg); border: 1px solid var(--line); border-radius: 6px; padding: .2rem .55rem; cursor: pointer; }}
  .cmd button:hover {{ border-color: var(--muted); }}
  footer {{ margin-top: 3rem; padding-bottom: 2rem; color: var(--muted); font-size: .875rem; }}
  footer p {{ border-top: 1px solid var(--line); padding-top: 1rem; }}
</style>
</head>
<body>
<main>
<h1>{e(title)}</h1>
<p class="lead">{lead}</p>
{"".join(sections)}<h2>Signing keys</h2>
<p>{" · ".join(keys)}</p>
</main>
<footer>
<p>Built with <a href="{project}">release-pkg-index</a>.</p>
</footer>
<script>
// A copy button on every command block; without JavaScript the page has none.
for (const pre of document.querySelectorAll("pre")) {{
  if (!navigator.clipboard) break;
  const box = document.createElement("div");
  box.className = "cmd";
  const bar = document.createElement("div");
  bar.className = "bar";
  pre.replaceWith(box);
  const button = document.createElement("button");
  button.type = "button";
  button.textContent = "Copy";
  button.addEventListener("click", async () => {{
    try {{
      await navigator.clipboard.writeText(pre.innerText.trimEnd() + "\\n");
      button.textContent = "Copied";
    }} catch {{
      button.textContent = "Failed";
    }}
    setTimeout(() => (button.textContent = "Copy"), 1500);
  }});
  bar.append(button);
  box.append(bar, pre);
}}
</script>
</body>
</html>
"""

with open(f"{site}/index.html", "w") as f:
    f.write(page)
