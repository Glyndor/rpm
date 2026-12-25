#!/usr/bin/env python3
"""Read the metadata of an rpm-md repository and compare two states of it (run as `python3 -I`).

    repo-state.py revision <repomd.xml>
    repo-state.py primary <repomd.xml>                     the href of the primary file
    repo-state.py packages <repomd.xml> <primary.xml.gz>   name, arch, epoch, version, release, sha256, location
    repo-state.py vercmp <a> <b>                           -1, 0 or 1, as rpm says it
    repo-state.py locations <repomd.xml>                   every file the index lists: href and sha256
    repo-state.py entries <repomd.xml>                     every file the index lists: sha256, size and href, as declared
    repo-state.py package-entries <repomd.xml> <primary.xml.gz>   every package: sha256, size, location and name, as declared
    repo-state.py order [--other-key] <served-repomd> <served-primary> <next-repomd> <next-primary> [<retired-file>]

`order` is the rule that keeps a repository from going backwards: the next state must have a
revision greater than the served one, must still carry every package name and architecture the
served one carries (unless the retired file names it), none of them may be older than the served
one, and a package that is the same version must be the same file (same sha256), since a version
that was published is never published again with other bytes.

With `--other-key` the next state is signed with a key other than the one the channel serves, so a
package of the same version carries other bytes (its signature is its own). Such a package is then
counted, not refused, and the count is printed on the standard output in one line. Every other
rule stays: a revision that is not greater, a package dropped and a version that goes back.

Versions are compared by rpm itself (`rpm --eval '%{lua: print(rpm.vercmp(...))}'`, epoch aside, which is a number):
a comparison written here would differ from the consumer's on the cases nobody thought of (a leading zero, `~`, `^`),
and the verdict on whether a repository goes backwards is the consumer's. There is no copy of rpmvercmp in this file.

Everything read here comes from a repository we published, and is still read as untrusted: the
files are size bounded, the primary file must match the checksum repomd.xml gives it, and an
href outside `repodata/` is refused.
"""
import gzip
import io
import hashlib
import os
import re
import subprocess
import sys
import xml.etree.ElementTree as ET
import zlib

REPO_NS = "{http://linux.duke.edu/metadata/repo}"
COMMON_NS = "{http://linux.duke.edu/metadata/common}"
MAX_XML_BYTES = 64 * 1024 * 1024
MAX_PRIMARY_BYTES = 512 * 1024 * 1024
RPM_TIMEOUT = 60  # seconds rpm may take to answer; REPO_STATE_RPM_TIMEOUT (1 to 999) replaces it, read once by main
EPOCH = re.compile(r"[0-9]{1,9}")
PRIMARY_HREF = re.compile(r"repodata/[0-9a-f]{64}-primary\.xml\.gz")
NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._+-]*")


class Refusal(Exception):
    pass


def read_bounded(path, limit):
    with open(path, "rb") as handle:
        data = handle.read(limit + 1)
    if len(data) > limit:
        raise Refusal(f"{path} is over {limit} bytes")
    return data


FORBIDDEN_MARKUP = ("<!DOCTYPE", "<!ENTITY")
XML_DECLARATION = re.compile(r"\ufeff?<\?xml\b[^>]*\?>")
FORBIDDEN_CHARACTER = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\ufffe\uffff]")
DECLARED_ENCODING = re.compile(r"""\bencoding\s*=\s*["']([^"']*)["']""")


def checked_document(data, path):
    """The bytes of a metadata document, known to be UTF-8 with no DOCTYPE or entity; refused before any parse.

    The parser is then handed these same bytes, so what was checked is what is read.
    """
    if data.startswith((b"\xff\xfe", b"\xfe\xff", b"\x00\x00\xfe\xff")):
        raise Refusal(f"{path} is not UTF-8 metadata")
    try:
        text = data.decode("utf-8")
    except UnicodeDecodeError:
        raise Refusal(f"{path} is not UTF-8 metadata") from None
    # UTF-16 without a byte order mark is valid UTF-8 (every other byte is NUL), and XML 1.0 forbids NUL and these
    if FORBIDDEN_CHARACTER.search(text):
        raise Refusal(f"{path} is not UTF-8 metadata")
    declaration = XML_DECLARATION.match(text)
    if declaration:
        declared = DECLARED_ENCODING.search(declaration.group(0))
        if declared and declared.group(1).lower() != "utf-8":
            raise Refusal(f"{path} is not UTF-8 metadata")
    for word in FORBIDDEN_MARKUP:
        if word in text:
            raise Refusal(f"{path} declares a DOCTYPE, which this metadata never has")
    return data


def read_index(path):
    """The root of a repomd.xml: in the repository namespace, with an entry per type and no type twice."""
    data = checked_document(read_bounded(path, MAX_XML_BYTES), path)
    root = ET.fromstring(data)
    if root.tag != f"{REPO_NS}repomd":
        raise Refusal(f"{path} is not a repository index")
    elements = root.findall(f"{REPO_NS}data")
    if not elements:
        raise Refusal(f"{path} lists no entry")
    types = []
    for element in elements:
        kind = element.get("type")
        if kind is None:
            raise Refusal(f"{path} lists an entry with no type")
        if kind in types:
            raise Refusal(f"{path} lists the type {kind} twice")
        types.append(kind)
    return root


def parse_repomd(path):
    root = read_index(path)
    revision = root.findtext(f"{REPO_NS}revision")
    if revision is None or not re.fullmatch(r"[0-9]{9,11}", revision):
        raise Refusal(f"{path} has no revision made of 9 to 11 ASCII digits")
    primary = None
    for data in root.findall(f"{REPO_NS}data"):
        if data.get("type") == "primary":
            primary = data
    if primary is None:
        raise Refusal(f"{path} lists no primary metadata")
    href = primary.find(f"{REPO_NS}location").get("href", "")
    if not PRIMARY_HREF.fullmatch(href):
        raise Refusal(f"the primary metadata of {path} is at '{href}', outside repodata/")
    checksum = primary.find(f"{REPO_NS}checksum")
    if checksum is None or checksum.get("type") != "sha256" or not re.fullmatch(r"[0-9a-f]{64}", checksum.text or ""):
        raise Refusal(f"{path} gives its primary metadata no sha256")
    return int(revision), href, checksum.text


DATA_HREF = re.compile(r"repodata/[0-9a-f]{64}-[a-z_]+\.(xml|sqlite)\.(gz|bz2|xz|zst)")


def locations(path):
    """Every file the index lists, with the sha256 it gives it, each in the form createrepo_c writes."""
    root = read_index(path)
    out = []
    for data in root.findall(f"{REPO_NS}data"):
        href = data.find(f"{REPO_NS}location").get("href", "")
        checksum = data.find(f"{REPO_NS}checksum")
        if not DATA_HREF.fullmatch(href) or checksum is None or checksum.get("type") != "sha256" or not re.fullmatch(r"[0-9a-f]{64}", checksum.text or ""):
            raise Refusal(f"{path} lists '{href}', which is not a file of the form the channel publishes")
        out.append((href, checksum.text))
    return out


CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]")
SIZE = re.compile(r"[0-9]{1,15}")
SHA256_HEX = re.compile(r"[0-9A-Fa-f]{64}")


def text_checked(value, field, n):
    """A path is handed over as it is, but a control character would break the line it is printed on."""
    if CONTROL.search(value):
        raise Refusal(f"{field} of entry {n} holds a control character")
    return value


def size_checked(value, n):
    if value is None or not SIZE.fullmatch(value):
        raise Refusal(f"size of entry {n} is not a size")
    return value


def digest_checked(value, n):
    if value is None or not SHA256_HEX.fullmatch(value):
        raise Refusal(f"sha256 of entry {n} is not a sha256 digest")
    return value.lower()


def entries(path):
    """Every `<data>` the index declares: the sha256, the size and the href it gives it, as declared.

    The href is not judged here: a signed index declares it, and whether a path is safe to read is the caller's decision.
    """
    root = read_index(path)
    out, seen = [], set()
    for n, data in enumerate(root.findall(f"{REPO_NS}data"), 1):
        location = data.find(f"{REPO_NS}location")
        checksum = data.find(f"{REPO_NS}checksum")
        size = data.find(f"{REPO_NS}size")
        if location is None or location.get("href") is None or checksum is None or checksum.get("type") != "sha256" or size is None:
            raise Refusal("the index lists an entry with no location, no sha256 or no size")
        if not location.get("href"):
            raise Refusal(f"entry {n} of {path} has an empty <location>")
        href = text_checked(location.get("href"), "href", n)
        if href in seen:
            raise Refusal(f"{path} lists the location {href} twice")
        seen.add(href)
        out.append((digest_checked(checksum.text, n), size_checked(size.text, n), href))
    return out


def package_entries(repomd, primary_path):
    """Every package the primary metadata lists: the sha256, the size of the file, the location and the name, as declared."""
    out, seen = [], set()
    for n, pkg in enumerate(primary_packages(repomd, primary_path), 1):
        name, href = package_name_and_href(pkg, n, primary_path)
        checksum = pkg.find(f"{COMMON_NS}checksum")
        size = pkg.find(f"{COMMON_NS}size")
        if checksum is None or checksum.get("type") != "sha256" or size is None:
            raise Refusal("a package of the primary metadata has no sha256 or size")
        if href in seen:
            raise Refusal(f"{primary_path} lists the location {href} twice")
        seen.add(href)
        out.append((digest_checked(checksum.text, n), size_checked(size.get("package"), n), href, name))
    return out


def primary_packages(repomd, primary_path):
    """The package elements of the primary metadata, which must match the checksum the index gives it."""
    _revision, href, want = parse_repomd(repomd)
    raw = read_bounded(primary_path, MAX_XML_BYTES)
    if hashlib.sha256(raw).hexdigest() != want:
        raise Refusal(f"{primary_path} does not match the checksum {repomd} gives it")
    if not href.startswith("repodata/" + want):
        raise Refusal(f"the name of the primary metadata of {repomd} is not its checksum")
    # read with a ceiling: a file that is a few kilobytes and a few gigabytes once decompressed is never decompressed whole
    with gzip.GzipFile(fileobj=io.BytesIO(raw)) as stream:
        xml = stream.read(MAX_PRIMARY_BYTES + 1)
    if len(xml) > MAX_PRIMARY_BYTES:
        raise Refusal("the primary metadata is too large once decompressed")
    checked_document(xml, primary_path)
    root = ET.fromstring(xml)
    if root.tag != f"{COMMON_NS}metadata":
        raise Refusal(f"{primary_path} is not a primary metadata")
    found = root.findall(f"{COMMON_NS}package")
    said = root.get("packages")
    if said is not None and (not re.fullmatch(r"[0-9]{1,9}", said) or int(said) != len(found)):
        raise Refusal(f"{primary_path} says {said} packages and holds {len(found)}")
    return found


def required(value, tag, n, path):
    """A value a package must carry: present, not empty, and free of control characters. Every printed field gets this."""
    if value is None:
        raise Refusal(f"{tag} of package {n} of {path} is missing")
    if not value:
        raise Refusal(f"package {n} of {path} has an empty {tag}")
    return text_checked(value, tag.strip("<>"), n)


def package_name_and_href(pkg, n, path):
    """The name and the location href of one package, checked as both readers need them."""
    name = required(pkg.findtext(f"{COMMON_NS}name"), "<name>", n, path)
    location = pkg.find(f"{COMMON_NS}location")
    href = required(None if location is None else location.get("href"), "href", n, path)
    return name, href


def packages(repomd, primary_path):
    rows = []
    for n, pkg in enumerate(primary_packages(repomd, primary_path), 1):
        name, href = package_name_and_href(pkg, n, primary_path)
        arch = required(pkg.findtext(f"{COMMON_NS}arch"), "<arch>", n, primary_path)
        version = pkg.find(f"{COMMON_NS}version")
        checksum = pkg.find(f"{COMMON_NS}checksum")
        if not NAME.fullmatch(name) or not NAME.fullmatch(arch) or version is None or checksum is None or checksum.get("type") != "sha256":
            raise Refusal("a package of the primary metadata has a malformed name, architecture or version")
        epoch = required(version.get("epoch"), "epoch", n, primary_path)
        if not EPOCH.fullmatch(epoch):
            raise Refusal(f"epoch of package {n} of {primary_path} is not a number")
        ver = required(version.get("ver"), "ver", n, primary_path)
        rel = required(version.get("rel"), "rel", n, primary_path)
        rows.append((name, arch, epoch, ver, rel, digest_checked(checksum.text, n), href))
    return rows


SAFE_EVR = re.compile(r"[A-Za-z0-9._+~^-]{1,128}")


def read_rpm_timeout():
    global RPM_TIMEOUT
    value = os.environ.get("REPO_STATE_RPM_TIMEOUT")
    if value is None:
        return
    if not re.fullmatch(r"[1-9][0-9]{0,2}", value):
        raise Refusal("REPO_STATE_RPM_TIMEOUT is not a number of seconds from 1 to 999")
    RPM_TIMEOUT = int(value)


def vercmp_pairs(pairs):
    """rpm's own answer (-1, 0, 1) for each pair of version or release strings, in one call of rpm."""
    if not pairs:
        return []
    for pair in pairs:
        for text in pair:
            if not SAFE_EVR.fullmatch(text or ""):
                raise Refusal(f"the version or release '{text}' is not one rpm is asked about")
    table = ",".join('{"%s","%s"}' % pair for pair in pairs)
    program = "%{lua: local t = {" + table + "}; local r = {}; for i, p in ipairs(t) do r[#r + 1] = rpm.vercmp(p[1], p[2]) end; print(table.concat(r, \" \"))}"
    try:
        done = subprocess.run(["rpm", "--eval", program], capture_output=True, text=True, timeout=RPM_TIMEOUT, check=False)
    except subprocess.TimeoutExpired:
        raise Refusal("rpm did not answer the version comparison") from None
    answers = done.stdout.split()
    if done.returncode != 0 or len(answers) != len(pairs) or any(a not in ("-1", "0", "1") for a in answers):
        raise Refusal("rpm did not answer the version comparison")
    return [int(a) for a in answers]


def evrcmp_all(pairs):
    """For pairs of (epoch, version, release) triples: -1, 0, 1 each, the epoch compared as the number it is."""
    out = [None] * len(pairs)
    todo = []
    for n, (a, b) in enumerate(pairs):
        ea, eb = int(a[0]), int(b[0])
        if ea != eb:
            out[n] = 1 if ea > eb else -1
        else:
            todo.append(n)
    for field in (1, 2):
        pending = [n for n in todo if out[n] is None]
        if not pending:
            break
        answers = vercmp_pairs([(pairs[n][0][field], pairs[n][1][field]) for n in pending])
        for n, answer in zip(pending, answers):
            if answer:
                out[n] = answer
    return [0 if o is None else o for o in out]


def order(argv, other_key=False):
    served = {(r[0], r[1]): r for r in packages(argv[0], argv[1])}
    following = {(r[0], r[1]): r for r in packages(argv[2], argv[3])}
    retired = set()
    if len(argv) > 4:
        for line in read_bounded(argv[4], 1 << 20).decode("ascii").splitlines():
            line = line.strip()
            if line and not line.startswith("#"):
                retired.add(line)
    problems = []
    other_bytes = 0
    if parse_repomd(argv[2])[0] <= parse_repomd(argv[0])[0]:
        problems.append(f"revision {parse_repomd(argv[2])[0]} is not greater than the served {parse_repomd(argv[0])[0]}")
    keys = [key for key in sorted(served) if key in following]
    verdicts = dict(zip(keys, evrcmp_all([(served[k][2:5], following[k][2:5]) for k in keys])))
    for key, old in sorted(served.items()):
        new = following.get(key)
        if new is None:
            if old[0] not in retired:
                problems.append(f"{old[0]}.{old[1]} is served and would be dropped")
            continue
        cmp = verdicts[key]
        if cmp > 0:
            problems.append(f"{old[0]}.{old[1]} would go from {old[2]}:{old[3]}-{old[4]} back to {new[2]}:{new[3]}-{new[4]}")
        elif cmp == 0 and old[5] != new[5]:
            if other_key:
                other_bytes += 1
            else:
                problems.append(f"{old[0]}-{old[3]}-{old[4]}.{old[1]} is served and would be published again with other bytes")
    if other_key:
        print(f"same version with other bytes: {other_bytes}")
    for line in problems:
        print(f"::error::{line}", file=sys.stderr)
    return 1 if problems else 0


def main(argv):
    # the output is UTF-8 whatever the locale: a name in another script is printed, not a traceback
    sys.stdout.reconfigure(encoding="utf-8", errors="strict")
    sys.stderr.reconfigure(encoding="utf-8", errors="strict")
    if len(argv) < 2:
        print(__doc__, file=sys.stderr)
        return 2
    try:
        read_rpm_timeout()
        cmd = argv[1]
        if cmd == "revision" and len(argv) == 3:
            print(parse_repomd(argv[2])[0])
        elif cmd == "primary" and len(argv) == 3:
            print(parse_repomd(argv[2])[1])
        elif cmd == "packages" and len(argv) == 4:
            for row in packages(argv[2], argv[3]):
                print("\t".join(row))
        elif cmd == "vercmp" and len(argv) == 4:
            print(vercmp_pairs([(argv[2], argv[3])])[0])
        elif cmd == "locations" and len(argv) == 3:
            for href, digest in locations(argv[2]):
                print(f"{href}\t{digest}")
        elif cmd == "entries" and len(argv) == 3:
            for digest, size, href in entries(argv[2]):
                print(f"{digest}\t{size}\t{href}")
        elif cmd == "package-entries" and len(argv) == 4:
            for digest, size, location, name in package_entries(argv[2], argv[3]):
                print(f"{digest}\t{size}\t{location}\t{name}")
        elif cmd == "order":
            # the one option is --other-key, and it comes before the positional arguments; any other option is refused
            other_key = len(argv) > 2 and argv[2] == "--other-key"
            rest = argv[3:] if other_key else argv[2:]
            if len(rest) not in (4, 5) or rest[0].startswith("--"):
                print(__doc__, file=sys.stderr)
                return 2
            return order(rest, other_key)
        else:
            print(__doc__, file=sys.stderr)
            return 2
    except (Refusal, ET.ParseError, OSError, EOFError, gzip.BadGzipFile, zlib.error, AttributeError, TypeError, ValueError, UnicodeError, LookupError, subprocess.SubprocessError) as err:
        print(f"::error::repo-state: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
