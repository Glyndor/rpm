#!/usr/bin/env bash
#
# scripts/verify/repo-state.py: the version comparison agrees with rpm's own, the metadata it reads
# is checked against the checksum repomd.xml gives it, and `order` refuses a repository that goes
# backwards: lower or equal revision, a dropped package, an older one, the same version with other
# bytes, a revision from the future.
# Requires: rpm, createrepo_c, gpg, python3 with cryptography.
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/lib.sh"
# shellcheck disable=SC1091 # the path is resolved at run time
. "$HERE/tests/fixtures/rpm/tree.sh"
RS="$HERE/scripts/verify/repo-state.py"
WORK="$(mktemp -d)"
trap 'fx_stop_agent; rm -rf "$WORK"' EXIT
pass=0; fail=0
check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok    $1"
	else fail=$((fail + 1)); echo "FAIL  $1 (want '$2', got '$3')"; fi
}
rs() { python3 -I "$RS" "$@"; }

# --- the comparison is rpm's: the script asks rpm, and says what rpm says, on the cases that differ between implementations
while read -r a b; do
	want="$(rpm --eval "%{lua: print(rpm.vercmp('$a', '$b'))}")"
	check "vercmp $a $b is rpm's answer ($want)" "$want" "$(rs vercmp "$a" "$b")"
done <<'PAIRS'
1.0 1.0
1.0 1.1
1.10 1.9
01 1
1.01 1.1
1.0.01 1.0.1
1.0.001 1.0.1
1.00 1
0001 2
6.2.0+r12 6.2.0
6.2.0 6.2.0+r12
6.2.0+r12 6.2.1
6.2.0+r9 6.2.0+r12
1.0~rc1 1.0
1.0~~ 1.0~
1.0^1 1.0
1.0 1.0^1
1.0^1 1.0.1
1.0^20260101 1.0^2026
12.glyndor.fc45 12.glyndor.fc44
1.0a 1.0
1.0 1.0a
1.0a 1.0b
a b
10 9a
1.0.0 1.0
0^20260716 0^20260612
1 1.0
1_0 1.0
1-0 1.0
PAIRS
check "a version with a character rpm is not asked about is refused" 1 "$(rs vercmp '1.0;x' 1.0 > /dev/null 2>&1; echo $?)"
check "so is an empty one" 1 "$(rs vercmp '' 1.0 > /dev/null 2>&1; echo $?)"
check "and one with a quote that could end the program" 1 "$(rs vercmp '1"}' 1.0 > /dev/null 2>&1; echo $?)"

# --- reading --------------------------------------------------------------------------------------
fx_init "$WORK"; fx_archive_key
mkdir -p "$WORK/in/p"; fx_rpm "$WORK/in/p" tiny 1.0.0 1.glyndor.any x86_64; fx_rpm "$WORK/in/p" other 2.0.0 1.glyndor.any x86_64
fx_build_tree "$WORK/old" "$FX_T1" "$WORK/in" > /dev/null 2>&1
O="$WORK/old/fc45/x86_64"
href="$(rs primary "$O/repodata/repomd.xml")"
check "the primary metadata is the one named by its checksum" 1 "$(printf '%s' "$href" | grep -cE '^repodata/[0-9a-f]{64}-primary\.xml\.gz$')"
check "the two packages and the bootstrap package are listed" 3 "$(rs packages "$O/repodata/repomd.xml" "$O/$href" | wc -l)"
check "each row carries name, arch, epoch, version, release and a sha256" 1 \
	"$(rs packages "$O/repodata/repomd.xml" "$O/$href" | grep -cE '^tiny	x86_64	0	1.0.0	1.glyndor.any	[0-9a-f]{64}	Packages/tiny-1.0.0-1.glyndor.any.x86_64.rpm$')"
cp "$O/$href" "$WORK/p.gz"; printf 'x' >> "$WORK/p.gz"
check "a primary file that does not match its checksum is refused" 1 "$(rs packages "$O/repodata/repomd.xml" "$WORK/p.gz" > /dev/null 2>&1; echo $?)"
sed 's#repodata/[0-9a-f]\{64\}-primary#../../etc/passwd-primary#' "$O/repodata/repomd.xml" > "$WORK/bad.xml"
check "an href outside repodata/ is refused" 1 "$(rs primary "$WORK/bad.xml" > /dev/null 2>&1; echo $?)"
printf '<repomd' > "$WORK/broken.xml"
check "a broken repomd.xml is refused, not read as empty" 1 "$(rs revision "$WORK/broken.xml" > /dev/null 2>&1; echo $?)"
check "no arguments is a usage error" 2 "$(rs > /dev/null 2>&1; echo $?)"

# --- entries: what an index declares, handed over without a judgment on the path ----------------------
dig1="$(printf '%064d' 1)"; dig2="$(printf '%064d' 2)"
cat > "$WORK/ent.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
<data type="filelists"><checksum type="sha256">$dig2</checksum><size>456</size><location href="repodata/$dig2-filelists.xml.gz"/></data>
</repomd>
XML
want_ent="$(printf '%s\t123\trepodata/%s-primary.xml.gz\n%s\t456\trepodata/%s-filelists.xml.gz' "$dig1" "$dig1" "$dig2" "$dig2")"
check "the entries of an index carry the size and the digest it declares" "$want_ent" "$(rs entries "$WORK/ent.xml")"
cat > "$WORK/ent-path.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/../../etc/passwd"/></data>
</repomd>
XML
check "a path the index declares is handed over as it is" "$(printf '%s\t123\trepodata/../../etc/passwd' "$dig1")" "$(rs entries "$WORK/ent-path.xml")"
check "and is not refused" 0 "$(rs entries "$WORK/ent-path.xml" > /dev/null 2>&1; echo $?)"
cat > "$WORK/ent-nosize.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
<data type="filelists"><checksum type="sha256">$dig2</checksum><location href="repodata/$dig2-filelists.xml.gz"/></data>
</repomd>
XML
check "an entry without a size is refused" 1 "$(rs entries "$WORK/ent-nosize.xml" > "$WORK/ent.out" 2>&1; echo $?)"
check "and the refusal is the repo-state error" 1 "$(grep -c '::error::repo-state:' "$WORK/ent.out")"
ent_index() { # <file> <size text> <href> <digest>: an index with one primary entry
	cat > "$1" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$4</checksum><size>$2</size><location href="$3"/></data>
</repomd>
XML
}
ent_index "$WORK/ent-12a.xml" 12a "repodata/$dig1-primary.xml.gz" "$dig1"
check "a size of 12a is refused" 1 "$(rs entries "$WORK/ent-12a.xml" > "$WORK/ent.out" 2>&1; echo $?)"
check "and it is named as not a size" 1 "$(grep -c 'is not a size' "$WORK/ent.out")"
ent_index "$WORK/ent-tab.xml" 123 "repodata/a&#9;b-primary.xml.gz" "$dig1"
check "an href holding a tab is refused" 1 "$(rs entries "$WORK/ent-tab.xml" > "$WORK/ent.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/ent.out")"
ent_index "$WORK/ent-nl.xml" 123 "repodata/a&#10;b-primary.xml.gz" "$dig1"
check "an href holding a newline is refused" 1 "$(rs entries "$WORK/ent-nl.xml" > "$WORK/ent.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/ent.out")"
ent_index "$WORK/ent-up.xml" 123 "repodata/$dig1-primary.xml.gz" "$(printf '%064X' 171)"
check "a digest in upper case is printed lower-cased" "$(printf '%s\t123\trepodata/%s-primary.xml.gz' "$(printf '%064x' 171)" "$dig1")" "$(rs entries "$WORK/ent-up.xml")"
cat > "$WORK/ent-open.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><open-size>123</open-size><location href="repodata/$dig1-primary.xml.gz"/></data>
</repomd>
XML
check "an entry with an open-size but no size is refused" 1 "$(rs entries "$WORK/ent-open.xml" > "$WORK/ent.out" 2>&1; echo $?)"
check "and named as an entry with no size" 1 "$(grep -c 'no location, no sha256 or no size' "$WORK/ent.out")"

# --- package-entries: the packages of a hand-written primary file (no rpm tooling needed) -------------
mkindex() { # <dir> <file>: the file, named by its checksum, and a repomd.xml that names it; prints the primary file
	local d="$1" h
	mkdir -p "$d/repodata"
	h="$(sha256sum "$2")"; h="${h%% *}"
	cp "$2" "$d/repodata/$h-primary.xml.gz"
	printf '<?xml version="1.0"?>\n<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>\n<data type="primary"><checksum type="sha256">%s</checksum><location href="repodata/%s-primary.xml.gz"/></data>\n</repomd>\n' "$h" "$h" > "$d/repodata/repomd.xml"
	echo "$d/repodata/$h-primary.xml.gz"
}
mkprimary_as() { # <dir> <count written in the root> <package element>...: a primary.xml, gzipped, named by its checksum
	local d="$1" c="$2"; shift 2
	mkdir -p "$d"
	printf '<?xml version="1.0"?>\n<metadata xmlns="http://linux.duke.edu/metadata/common" packages="%s">\n%s\n</metadata>\n' "$c" "$*" > "$d/primary.xml"
	gzip -n -c "$d/primary.xml" > "$d/primary.gz"
	mkindex "$d" "$d/primary.gz"
}
mkprimary() { # <dir> <package element>...
	local d="$1"; shift
	mkprimary_as "$d" "$#" "$@"
}
pkgxml() { # <name> <size element> <href> <digest>: one package element of the common namespace
	printf '<package type="rpm"><name>%s</name><arch>x86_64</arch><version epoch="0" ver="1.0.0" rel="1.glyndor.any"/><checksum type="sha256" pkgid="YES">%s</checksum>%s<location href="%s"/></package>' "$1" "$4" "$2" "$3"
}
S_TINY='<size package="4321" installed="10" archive="20"/>'
S_OTHER='<size package="8765" installed="10" archive="20"/>'
P_TINY='Packages/tiny-1.0.0-1.glyndor.any.x86_64.rpm'
P_OTHER='Packages/other-2.0.0-1.glyndor.any.x86_64.rpm'
pk="$(mkprimary "$WORK/pk" "$(pkgxml tiny "$S_TINY" "$P_TINY" "$dig1")" "$(pkgxml other "$S_OTHER" "$P_OTHER" "$dig2")")"
PK_RM="$WORK/pk/repodata/repomd.xml"
want_pk="$(printf '%s\t4321\t%s\ttiny\n%s\t8765\t%s\tother' "$dig1" "$P_TINY" "$dig2" "$P_OTHER")"
check "the packages of the primary metadata carry the size and the digest it declares" "$want_pk" "$(rs package-entries "$PK_RM" "$pk")"
cp "$pk" "$WORK/pk-bad.gz"; printf 'x' >> "$WORK/pk-bad.gz"
check "a primary metadata that does not match the checksum the index gives it is refused" 1 "$(rs package-entries "$PK_RM" "$WORK/pk-bad.gz" > "$WORK/pk.out" 2>&1; echo $?)"
check "and the refusal is the repo-state error" 1 "$(grep -c '::error::repo-state:' "$WORK/pk.out")"
nosize="$(mkprimary "$WORK/pk2" "$(pkgxml tiny '<size installed="10" archive="20"/>' "$P_TINY" "$dig1")")"
check "a package whose size has no package attribute is refused" 1 "$(rs package-entries "$WORK/pk2/repodata/repomd.xml" "$nosize" > "$WORK/pk.out" 2>&1; echo $?)"
check "and named as not a size" 1 "$(grep -c 'is not a size' "$WORK/pk.out")"
s12="$(mkprimary "$WORK/pk3" "$(pkgxml tiny '<size package="12a" installed="10" archive="20"/>' "$P_TINY" "$dig1")")"
check "a package size of 12a is refused" 1 "$(rs package-entries "$WORK/pk3/repodata/repomd.xml" "$s12" > "$WORK/pk.out" 2>&1; echo $?)"
check "and named as not a size" 1 "$(grep -c 'is not a size' "$WORK/pk.out")"
tabp="$(mkprimary "$WORK/pk4" "$(pkgxml tiny "$S_TINY" 'Packages/a&#9;b.rpm' "$dig1")")"
check "a package href holding a tab is refused" 1 "$(rs package-entries "$WORK/pk4/repodata/repomd.xml" "$tabp" > "$WORK/pk.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/pk.out")"
nlp="$(mkprimary "$WORK/pk5" "$(pkgxml tiny "$S_TINY" 'Packages/a&#10;b.rpm' "$dig1")")"
check "a package href holding a newline is refused" 1 "$(rs package-entries "$WORK/pk5/repodata/repomd.xml" "$nlp" > "$WORK/pk.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/pk.out")"
upp="$(mkprimary "$WORK/pk6" "$(pkgxml tiny "$S_TINY" "$P_TINY" "$(printf '%064X' 171)")")"
check "a package digest in upper case is printed lower-cased" "$(printf '%s\t4321\t%s\ttiny' "$(printf '%064x' 171)" "$P_TINY")" "$(rs package-entries "$WORK/pk6/repodata/repomd.xml" "$upp")"

# --- hostile or broken input: one error line and exit 1 for every subcommand, never a traceback, never read as empty
printf '\x1f\x8b\x08\x00\x00\x00\x00\x00\x00\x03\xff\xff\xff\x00garbage' > "$WORK/corrupt.gz"
cor="$(mkindex "$WORK/cor" "$WORK/corrupt.gz")"
check "a primary whose deflate stream is corrupt, with the checksum the index gives, is refused" 1 "$(rs package-entries "$WORK/cor/repodata/repomd.xml" "$cor" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is one error line, not a traceback" 1 "$(grep -c '^::error::repo-state: ' "$WORK/h.out")"
check "and no traceback is printed" 0 "$(grep -c 'Traceback' "$WORK/h.out")"
check "the same corrupt primary is refused by packages too" 1 "$(rs packages "$WORK/cor/repodata/repomd.xml" "$cor" > "$WORK/h.out" 2>&1; echo $?)"
check "and by packages it is one error line, not a traceback" 0 "$(grep -c 'Traceback' "$WORK/h.out")"
head -c "$(( $(stat -c%s "$pk") / 2 ))" "$pk" > "$WORK/trunc.gz"
tr="$(mkindex "$WORK/tr" "$WORK/trunc.gz")"
check "a truncated gzip with the checksum the index gives is refused" 1 "$(rs package-entries "$WORK/tr/repodata/repomd.xml" "$tr" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is one error line, not a traceback" 1 "$(grep -c '^::error::repo-state: ' "$WORK/h.out")"
printf 'this is not gzip at all\n' > "$WORK/plain.gz"
pl="$(mkindex "$WORK/pl" "$WORK/plain.gz")"
check "a file that is not gzip, with the checksum the index gives, is refused" 1 "$(rs package-entries "$WORK/pl/repodata/repomd.xml" "$pl" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is one error line, not a traceback" 1 "$(grep -c '^::error::repo-state: ' "$WORK/h.out")"
cat > "$WORK/nons.xml" <<XML
<?xml version="1.0"?>
<repomd><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
</repomd>
XML
check "an index in no namespace is refused, not read as empty" 1 "$(rs entries "$WORK/nons.xml" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is named as not a repository index" 1 "$(grep -c 'is not a repository index' "$WORK/h.out")"
printf '<?xml version="1.0"?>\n<metadata xmlns="http://example.org/other">%s</metadata>\n' "$(pkgxml tiny "$S_TINY" "$P_TINY" "$dig1")" > "$WORK/other.xml"
gzip -n -c "$WORK/other.xml" > "$WORK/other.gz"
ot="$(mkindex "$WORK/ot" "$WORK/other.gz")"
check "a primary metadata in another namespace is refused, not read as empty" 1 "$(rs package-entries "$WORK/ot/repodata/repomd.xml" "$ot" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is named as not a primary metadata" 1 "$(grep -c 'is not a primary metadata' "$WORK/h.out")"
cnt="$(mkprimary_as "$WORK/cnt" 3 "$(pkgxml tiny "$S_TINY" "$P_TINY" "$dig1")" "$(pkgxml other "$S_OTHER" "$P_OTHER" "$dig2")")"
check "a primary that says 3 packages and holds 2 is refused" 1 "$(rs package-entries "$WORK/cnt/repodata/repomd.xml" "$cnt" > "$WORK/h.out" 2>&1; echo $?)"
check "and it is named with both counts" 1 "$(grep -c 'says 3 packages and holds 2' "$WORK/h.out")"
u1="$(mkprimary "$WORK/u1" "$(pkgxml tiny "$S_TINY" 'Packages/a&#x2028;b.rpm' "$dig1")")"
check "an href holding U+2028 is refused" 1 "$(rs package-entries "$WORK/u1/repodata/repomd.xml" "$u1" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/h.out")"
u2="$(mkprimary "$WORK/u2" "$(pkgxml 'ti&#x85;ny' "$S_TINY" "$P_TINY" "$dig1")")"
check "a name holding U+0085 is refused" 1 "$(rs package-entries "$WORK/u2/repodata/repomd.xml" "$u2" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'name of entry 1 holds a control character' "$WORK/h.out")"
cat > "$WORK/twice.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
<data type="primary"><checksum type="sha256">$dig2</checksum><size>456</size><location href="repodata/$dig2-primary.xml.gz"/></data>
</repomd>
XML
check "an index listing the primary type twice is refused" 1 "$(rs entries "$WORK/twice.xml" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as the type listed twice" 1 "$(grep -c 'lists the type primary twice' "$WORK/h.out")"
cat > "$WORK/emptyhref.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href=""/></data>
</repomd>
XML
check "an index with an empty href is refused" 1 "$(rs entries "$WORK/emptyhref.xml" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as an empty location" 1 "$(grep -c 'has an empty <location>' "$WORK/h.out")"
en="$(mkprimary "$WORK/en" "$(pkgxml '' "$S_TINY" "$P_TINY" "$dig1")")"
check "a package with an empty name is refused" 1 "$(rs package-entries "$WORK/en/repodata/repomd.xml" "$en" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as an empty name" 1 "$(grep -c 'has an empty <name>' "$WORK/h.out")"
dl="$(mkprimary "$WORK/dl" "$(pkgxml tiny "$S_TINY" "$P_TINY" "$dig1")" "$(pkgxml other "$S_OTHER" "$P_TINY" "$dig2")")"
check "two packages with one location are refused" 1 "$(rs package-entries "$WORK/dl/repodata/repomd.xml" "$dl" > "$WORK/h.out" 2>&1; echo $?)"
check "and named with the location" 1 "$(grep -c "lists the location $P_TINY twice" "$WORK/h.out")"
cat > "$WORK/doctype.xml" <<XML
<?xml version="1.0"?>
<!DOCTYPE repomd [<!ENTITY e "x">]>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
</repomd>
XML
check "an index that declares a DOCTYPE with an entity is refused before it is parsed" 1 "$(rs entries "$WORK/doctype.xml" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a DOCTYPE" 1 "$(grep -c 'declares a DOCTYPE, which this metadata never has' "$WORK/h.out")"
printf '<?xml version="1.0"?>\n<!DOCTYPE metadata [<!ENTITY e "x">]>\n<metadata xmlns="http://linux.duke.edu/metadata/common" packages="1">%s</metadata>\n' "$(pkgxml tiny "$S_TINY" "$P_TINY" "$dig1")" > "$WORK/dt.xml"
gzip -n -c "$WORK/dt.xml" > "$WORK/dt.gz"
dt="$(mkindex "$WORK/dt" "$WORK/dt.gz")"
check "a primary that declares a DOCTYPE with an entity is refused" 1 "$(rs package-entries "$WORK/dt/repodata/repomd.xml" "$dt" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a DOCTYPE" 1 "$(grep -c 'declares a DOCTYPE, which this metadata never has' "$WORK/h.out")"
cat > "$WORK/three.xml" <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/$dig1-primary.xml.gz"/></data>
<data type="filelists"><checksum type="sha256">$dig2</checksum><size>456</size><location href="repodata/$dig2-filelists.xml.gz"/></data>
<data type="other"><checksum type="sha256">$dig2</checksum><size>789</size><location href="repodata/$dig2-other.xml.gz"/></data>
</repomd>
XML
check "an index with primary, filelists and other once each is still read" 3 "$(rs entries "$WORK/three.xml" | wc -l)"

# --- encoding: the metadata is UTF-8, so any other document is refused before the parser sees it
cat > "$WORK/gen.py" <<'PY'
import gzip, sys
kind, mode, out = sys.argv[1], sys.argv[2], sys.argv[3]
D = "1" * 64
if kind == "index":
    body = ('<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>\n'
            '<data type="primary"><checksum type="sha256">' + D + '</checksum><size>123</size>'
            '<location href="repodata/&e;' + D + '-primary.xml.gz"/></data>\n</repomd>\n')
else:
    body = ('<metadata xmlns="http://linux.duke.edu/metadata/common" packages="1">'
            '<package type="rpm"><name>tiny</name><arch>x86_64</arch><version epoch="0" ver="1.0.0" rel="1.glyndor.any"/>'
            '<checksum type="sha256" pkgid="YES">' + D + '</checksum><size package="4321" installed="10" archive="20"/>'
            '<location href="Packages/&e;tiny.rpm"/></package></metadata>\n')
if mode == "cp037":
    # an ASCII declaration, then the body in cp037: the DOCTYPE is in bytes a byte scan does not recognise
    text, encoding = ('<!DOCTYPE x [<!ENTITY e "y">]>\n' + body), "cp037"
    data = b'<?xml version="1.0" encoding="cp037"?>\n' + text.encode(encoding)
elif mode == "utf16":
    text, encoding = ('<?xml version="1.0" encoding="utf-16"?>\n' + body.replace("&e;", "")), "utf-16"
elif mode == "latin1":
    text, encoding = ('<?xml version="1.0" encoding="ISO-8859-1"?>\n<!-- caf\u00e9 -->\n' + body.replace("&e;", "")), "latin-1"
elif mode == "upper":
    text, encoding = ('<?xml version="1.0" encoding="utf-8"?>\n' + body.replace("&e;", "")), "utf-8"
else:
    text, encoding = body.replace("&e;", ""), "utf-8"
if mode != "cp037":
    data = text.encode(encoding)
if kind == "primary":
    data = gzip.compress(data, mtime=0)
open(out, "wb").write(data)
PY
python3 -I "$WORK/gen.py" index cp037 "$WORK/enc-cp037.xml"
check "an index encoded in cp037, declaring a DOCTYPE with an entity, is refused before it is parsed" 1 "$(rs entries "$WORK/enc-cp037.xml" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and nothing is printed on stdout" 0 "$(wc -c < "$WORK/enc.out")"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" index utf16 "$WORK/enc-utf16.xml"
check "an index in UTF-16 with a BOM is refused" 1 "$(rs entries "$WORK/enc-utf16.xml" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" index latin1 "$WORK/enc-latin1.xml"
check "an index in ISO-8859-1, declared as such, with an e-acute in a comment is refused" 1 "$(rs entries "$WORK/enc-latin1.xml" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" index upper "$WORK/enc-upper.xml"
check "an index declaring encoding utf-8 in lower case is accepted" 1 "$(rs entries "$WORK/enc-upper.xml" | wc -l)"
python3 -I "$WORK/gen.py" index none "$WORK/enc-none.xml"
check "an index with no declaration is accepted" 1 "$(rs entries "$WORK/enc-none.xml" | wc -l)"
python3 -I "$WORK/gen.py" primary cp037 "$WORK/enc-cp037.gz"
ecp="$(mkindex "$WORK/ecp" "$WORK/enc-cp037.gz")"
check "a primary encoded in cp037, declaring a DOCTYPE with an entity, is refused" 1 "$(rs package-entries "$WORK/ecp/repodata/repomd.xml" "$ecp" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" primary utf16 "$WORK/enc-utf16.gz"
eu="$(mkindex "$WORK/eu" "$WORK/enc-utf16.gz")"
check "a primary in UTF-16 with a BOM is refused" 1 "$(rs package-entries "$WORK/eu/repodata/repomd.xml" "$eu" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" primary latin1 "$WORK/enc-latin1.gz"
el="$(mkindex "$WORK/el" "$WORK/enc-latin1.gz")"
check "a primary in ISO-8859-1, declared as such, is refused" 1 "$(rs package-entries "$WORK/el/repodata/repomd.xml" "$el" > "$WORK/enc.out" 2> "$WORK/enc.err"; echo $?)"
check "and named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/enc.err")"
python3 -I "$WORK/gen.py" primary upper "$WORK/enc-upper.gz"
eup="$(mkindex "$WORK/eup" "$WORK/enc-upper.gz")"
check "a primary declaring encoding utf-8 in lower case is accepted" 1 "$(rs package-entries "$WORK/eup/repodata/repomd.xml" "$eup" | wc -l)"
python3 -I "$WORK/gen.py" primary none "$WORK/enc-none.gz"
enn="$(mkindex "$WORK/enn" "$WORK/enc-none.gz")"
check "a primary with no declaration is accepted" 1 "$(rs package-entries "$WORK/enn/repodata/repomd.xml" "$enn" | wc -l)"
dup="$(cat <<XML
<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">$dig1</checksum><size>123</size><location href="repodata/same.xml.gz"/></data>
<data type="filelists"><checksum type="sha256">$dig2</checksum><size>456</size><location href="repodata/same.xml.gz"/></data>
</repomd>
XML
)"
printf '%s\n' "$dup" > "$WORK/samehref.xml"
check "two entries with one location are refused, whatever their types" 1 "$(rs entries "$WORK/samehref.xml" > "$WORK/enc.out" 2>&1; echo $?)"
check "and named as the location listed twice" 1 "$(grep -c 'lists the location repodata/same.xml.gz twice' "$WORK/enc.out")"
ue="$(mkprimary "$WORK/ue" "$(pkgxml 'é' "$S_TINY" "$P_TINY" "$dig1")")"
check "under LC_ALL=C a package name with e-acute is printed as UTF-8 and exits 0" "$(printf '%s\t4321\t%s\t%s\n' "$dig1" "$P_TINY" 'é' | sha256sum)" "$(LC_ALL=C LANG=C PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 python3 -I -X utf8=0 "$RS" package-entries "$WORK/ue/repodata/repomd.xml" "$ue" 2> "$WORK/ue.err" | sha256sum)"
check "and that run exits 0" 0 "$(LC_ALL=C LANG=C PYTHONUTF8=0 PYTHONCOERCECLOCALE=0 python3 -I -X utf8=0 "$RS" package-entries "$WORK/ue/repodata/repomd.xml" "$ue" > /dev/null 2>&1; echo $?)"
check "and it prints no traceback" 0 "$(grep -c 'Traceback' "$WORK/ue.err")"

# --- packages: a missing field is one error line, and a field with a line break is refused by every subcommand
pkgraw() { # <name> <version element> <checksum element> <size element> <location element>: one package, the parts as given
	printf '<package type="rpm"><name>%s</name><arch>x86_64</arch>%s%s%s%s</package>' "$1" "$2" "$3" "$4" "$5"
}
PK_SUM="<checksum type=\"sha256\" pkgid=\"YES\">$dig1</checksum>"
PK_VER='<version epoch="0" ver="1.0.0" rel="1.glyndor.any"/>'
PK_LOC="<location href=\"$P_TINY\"/>"
mvx="$(mkprimary "$WORK/mvx" "$(pkgraw tiny '<version epoch="0" rel="1.glyndor.any"/>' "$PK_SUM" "$S_TINY" "$PK_LOC")")"
check "a package whose version has no ver is refused by packages" 1 "$(rs packages "$WORK/mvx/repodata/repomd.xml" "$mvx" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a missing field, one error line, no traceback" 1 "$(grep -c '^::error::repo-state: ver of package 1 of .* is missing$' "$WORK/h.out")"
check "and no traceback is printed" 0 "$(grep -c 'Traceback' "$WORK/h.out")"
mlx="$(mkprimary "$WORK/mlx" "$(pkgraw tiny "$PK_VER" "$PK_SUM" "$S_TINY" '<location/>')")"
check "a package whose location has no href is refused by packages" 1 "$(rs packages "$WORK/mlx/repodata/repomd.xml" "$mlx" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a missing href, one error line, no traceback" 1 "$(grep -c '^::error::repo-state: href of package 1 of .* is missing$' "$WORK/h.out")"
check "and no traceback is printed" 0 "$(grep -c 'Traceback' "$WORK/h.out")"
mcx="$(mkprimary "$WORK/mcx" "$(pkgraw tiny "$PK_VER" '<checksum type="sha256"/>' "$S_TINY" "$PK_LOC")")"
check "a package whose checksum has no digest is refused by packages" 1 "$(rs packages "$WORK/mcx/repodata/repomd.xml" "$mcx" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as not a sha256 digest, one error line, no traceback" 1 "$(grep -c '^::error::repo-state: sha256 of entry 1 is not a sha256 digest$' "$WORK/h.out")"
check "and no traceback is printed" 0 "$(grep -c 'Traceback' "$WORK/h.out")"
mnl="$(mkprimary "$WORK/mnl" "$(pkgraw 'tiny&#10;' "$PK_VER" "$PK_SUM" "$S_TINY" "$PK_LOC")")"
check "a name with a trailing line break is refused by packages" 1 "$(rs packages "$WORK/mnl/repodata/repomd.xml" "$mnl" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'name of entry 1 holds a control character' "$WORK/h.out")"
check "and a name with a trailing line break is refused by package-entries" 1 "$(rs package-entries "$WORK/mnl/repodata/repomd.xml" "$mnl" > "$WORK/h.out" 2>&1; echo $?)"
mlnl="$(mkprimary "$WORK/mlnl" "$(pkgraw tiny "$PK_VER" "$PK_SUM" "$S_TINY" '<location href="Packages/a.rpm&#10;"/>')")"
check "a location href with a trailing line break is refused by packages" 1 "$(rs packages "$WORK/mlnl/repodata/repomd.xml" "$mlnl" > "$WORK/h.out" 2>&1; echo $?)"
check "and named as a control character" 1 "$(grep -c 'href of entry 1 holds a control character' "$WORK/h.out")"
check "and a location href with a trailing line break is refused by package-entries" 1 "$(rs package-entries "$WORK/mlnl/repodata/repomd.xml" "$mlnl" > "$WORK/h.out" 2>&1; echo $?)"
hn="$(basename "$pk")"; hsha="${hn%%-primary.xml.gz}"
printf '<?xml version="1.0"?>\n<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>\n<data type="primary"><checksum type="sha256">%s</checksum><location href="repodata/%s&#10;"/></data>\n</repomd>\n' "$hsha" "$hn" > "$WORK/nlh.xml"
check "a primary href in the index with a trailing line break is refused by entries" 1 "$(rs entries "$WORK/nlh.xml" > "$WORK/h.out" 2>&1; echo $?)"
check "and by packages" 1 "$(rs packages "$WORK/nlh.xml" "$pk" > "$WORK/h.out" 2>&1; echo $?)"
check "and by package-entries" 1 "$(rs package-entries "$WORK/nlh.xml" "$pk" > "$WORK/h.out" 2>&1; echo $?)"
check "a well-formed primary prints the row of each package exactly" "$(printf 'tiny\tx86_64\t0\t1.0.0\t1.glyndor.any\t%s\t%s\nother\tx86_64\t0\t1.0.0\t1.glyndor.any\t%s\t%s' "$dig1" "$P_TINY" "$dig2" "$P_OTHER")" "$(rs packages "$PK_RM" "$pk")"

# --- UTF-16 without a byte order mark is valid UTF-8 byte for byte (NUL bytes are legal UTF-8): refused by the gate
python3 -I - "$WORK" <<'PY'
import gzip, sys
d = sys.argv[1]
D = "1" * 64
index = ('<?xml version="1.0"?>\n<!DOCTYPE repomd [<!ENTITY e "repodata/">]>\n'
         '<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>\n'
         '<data type="primary"><checksum type="sha256">' + D + '</checksum><size>123</size>'
         '<location href="&e;' + D + '-primary.xml.gz"/></data>\n</repomd>\n')
primary = ('<?xml version="1.0"?>\n<!DOCTYPE metadata [<!ENTITY e "y">]>\n'
           '<metadata xmlns="http://linux.duke.edu/metadata/common" packages="1">'
           '<package type="rpm"><name>tiny</name><arch>x86_64</arch><version epoch="0" ver="1.0.0" rel="1.glyndor.any"/>'
           '<checksum type="sha256" pkgid="YES">' + D + '</checksum><size package="4321" installed="10" archive="20"/>'
           '<location href="Packages/&e;tiny.rpm"/></package></metadata>\n')
for enc in ("utf-16-le", "utf-16-be"):
    tag = enc[-2:]
    open(f"{d}/index-{tag}.xml", "wb").write(index.encode(enc))
    open(f"{d}/primary-{tag}.gz", "wb").write(gzip.compress(primary.encode(enc), mtime=0))
open(f"{d}/nul.xml", "wb").write('<?xml version="1.0"?>\n<!-- a\x00b -->\n'.encode("utf-8") + index.split("\n", 1)[1].encode("utf-8"))
open(f"{d}/ctl.xml", "wb").write('<?xml version="1.0"?>\n<!-- a\x01b -->\n'.encode("utf-8") + index.split("\n", 1)[1].encode("utf-8"))
PY
check "an index in UTF-16LE without a byte order mark, with a DOCTYPE and an entity, is refused" 1 "$(rs entries "$WORK/index-le.xml" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and nothing is printed on stdout" 0 "$(wc -c < "$WORK/u16.out")"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"
check "an index in UTF-16BE without a byte order mark is refused" 1 "$(rs entries "$WORK/index-be.xml" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and nothing is printed on stdout" 0 "$(wc -c < "$WORK/u16.out")"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"
ule="$(mkindex "$WORK/ule" "$WORK/primary-le.gz")"
check "a primary in UTF-16LE without a byte order mark is refused" 1 "$(rs package-entries "$WORK/ule/repodata/repomd.xml" "$ule" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and nothing is printed on stdout" 0 "$(wc -c < "$WORK/u16.out")"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"
ube="$(mkindex "$WORK/ube" "$WORK/primary-be.gz")"
check "a primary in UTF-16BE without a byte order mark is refused" 1 "$(rs package-entries "$WORK/ube/repodata/repomd.xml" "$ube" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"
check "a UTF-8 index with a single NUL in a comment is refused" 1 "$(rs entries "$WORK/nul.xml" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"
check "a UTF-8 index with a C0 control character other than tab, LF or CR in a comment is refused" 1 "$(rs entries "$WORK/ctl.xml" > "$WORK/u16.out" 2> "$WORK/u16.err"; echo $?)"
check "and it is named as not UTF-8 metadata" 1 "$(grep -c 'is not UTF-8 metadata' "$WORK/u16.err")"

# --- rpm that does not answer in time, and an epoch that is not a number
mkdir -p "$WORK/stub"; printf '#!/bin/sh\nexec sleep 20\n' > "$WORK/stub/rpm"; chmod +x "$WORK/stub/rpm"
t0=$SECONDS
check "an rpm that does not answer in time is refused" 1 "$(PATH="$WORK/stub:$PATH" REPO_STATE_RPM_TIMEOUT=1 python3 -I "$RS" vercmp 1.0 1.1 > "$WORK/rpm.out" 2>&1; echo $?)"
check "and named once, as the version comparison that was not answered" 1 "$(grep -c '^::error::repo-state: rpm did not answer the version comparison$' "$WORK/rpm.out")"
check "and no traceback is printed" 0 "$(grep -c 'Traceback' "$WORK/rpm.out")"
check "and it ends within ten seconds" 1 "$([ $((SECONDS - t0)) -lt 10 ] && echo 1 || echo 0)"
n_ep=0
for ep in abc -1 '١' 1234567890; do
	n_ep=$((n_ep + 1)); d="$WORK/ep$n_ep"
	p="$(mkprimary "$d" "$(pkgraw tiny "<version epoch=\"$ep\" ver=\"1.0.0\" rel=\"1.glyndor.any\"/>" "$PK_SUM" "$S_TINY" "$PK_LOC")")"
	check "an epoch of '$ep' is refused by packages" 1 "$(rs packages "$d/repodata/repomd.xml" "$p" > "$WORK/h.out" 2>&1; echo $?)"
	check "and named as not a number, with no traceback" 1 "$(grep -c '^::error::repo-state: epoch of package 1 of .* is not a number$' "$WORK/h.out")"
done
epb="$(mkprimary "$WORK/epb" "$(pkgraw tiny '<version epoch="abc" ver="1.0.0" rel="1.glyndor.any"/>' "$PK_SUM" "$S_TINY" "$PK_LOC")")"
check "order refuses a served index whose epoch is not a number" 1 "$(rs order "$WORK/epb/repodata/repomd.xml" "$epb" "$PK_RM" "$pk" > "$WORK/h.out" 2>&1; echo $?)"
check "and names the epoch" 1 "$(grep -c 'epoch of package 1 of .* is not a number' "$WORK/h.out")"
check "order refuses a following index whose epoch is not a number" 1 "$(rs order "$PK_RM" "$pk" "$WORK/epb/repodata/repomd.xml" "$epb" > "$WORK/h.out" 2>&1; echo $?)"
check "and names the epoch" 1 "$(grep -c 'epoch of package 1 of .* is not a number' "$WORK/h.out")"
ep0="$(mkprimary "$WORK/ep0" "$(pkgraw tiny '<version epoch="0" ver="1.0.0" rel="1.glyndor.any"/>' "$PK_SUM" "$S_TINY" "$PK_LOC")")"
check "an epoch of 0 is accepted" "$(printf 'tiny\tx86_64\t0\t1.0.0\t1.glyndor.any\t%s\t%s' "$dig1" "$P_TINY")" "$(rs packages "$WORK/ep0/repodata/repomd.xml" "$ep0")"
ep12="$(mkprimary "$WORK/ep12" "$(pkgraw tiny '<version epoch="12" ver="1.0.0" rel="1.glyndor.any"/>' "$PK_SUM" "$S_TINY" "$PK_LOC")")"
check "an epoch of 12 is accepted" "$(printf 'tiny\tx86_64\t12\t1.0.0\t1.glyndor.any\t%s\t%s' "$dig1" "$P_TINY")" "$(rs packages "$WORK/ep12/repodata/repomd.xml" "$ep12")"

# --- order-------------------------------------------------------------------------------------------
build() { # <name> <epoch> <root>: a tree of fc45 only
	fx_build_tree "$WORK/$1" "$2" "$3" > /dev/null 2>&1
}
state() { # <tree name> -> the two files `order` wants for fc45/x86_64
	local d="$WORK/$1/fc45/x86_64"; echo "$d/repodata/repomd.xml $d/$(rs primary "$d/repodata/repomd.xml")"
}
order() { # <served tree> <next tree> [retired file]
	# shellcheck disable=SC2046 # two words each
	rs order $(state "$1") $(state "$2") ${3:+"$3"}
}
order_rc() { order "$@" > "$WORK/order.out" 2>&1; echo $?; }
build same "$FX_T2" "$WORK/in"
check "the same packages at a later revision are accepted" 0 "$(order_rc old same)"
check "the same revision is refused" 1 "$(order_rc old old)"
check "an older revision is refused" 1 "$(order_rc same old)"
check "and says so" 1 "$(order old same >/dev/null 2>&1; order same old 2>&1 | grep -c 'is not greater than the served')"

mkdir -p "$WORK/in2/p"; fx_rpm "$WORK/in2/p" tiny 1.0.1 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in2/p/"
build newer "$FX_T2" "$WORK/in2"
check "a newer version is accepted" 0 "$(order_rc old newer)"
check "going back to the older version is refused" 1 "$(order_rc newer old)"
check "even at a later revision" 1 "$(build back 1790000300 "$WORK/in"; order_rc newer back)"
check "and says which package" 1 "$(grep -c 'tiny.x86_64 would go from' "$WORK/order.out")"

mkdir -p "$WORK/in3/p"; cp "$WORK/in/p/tiny-1.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in3/p/"
build dropped "$FX_T2" "$WORK/in3"
check "a package that is no longer built is refused" 1 "$(order_rc old dropped)"
check "and named" 1 "$(grep -c 'other.x86_64 is served and would be dropped' "$WORK/order.out")"
printf '# retired on purpose\nother\n' > "$WORK/retired.txt"
check "unless the retired file names it" 0 "$(order_rc old dropped "$WORK/retired.txt")"
printf 'oth\n' > "$WORK/retired2.txt"
check "a retired entry is a whole name, not a prefix" 1 "$(order_rc old dropped "$WORK/retired2.txt")"

mkdir -p "$WORK/in4/p"; fx_rpm "$WORK/in4/p" tiny 1.0.0 1.glyndor.any x86_64 vendor=Glyndor packager="Glyndor <noreply@glyndor.net>" provides=extra
fx_rpm "$WORK/in4/p" other 2.0.0 1.glyndor.any x86_64
build bytes "$FX_T2" "$WORK/in4"
check "the same version with other bytes is refused" 1 "$(order_rc old bytes)"
check "and says it would be published again" 1 "$(grep -c 'tiny-1.0.0-1.glyndor.any.x86_64 is served and would be published again with other bytes' "$WORK/order.out")"

# the same version written another way is the same version for rpm, so it must be the same bytes
mkdir -p "$WORK/in5/p"; fx_rpm "$WORK/in5/p" tiny 1.0.01 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in5/p/"
mkdir -p "$WORK/in6/p"; fx_rpm "$WORK/in6/p" tiny 1.0.1 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in6/p/"
build zero1 "$FX_T1" "$WORK/in5"; build zero2 "$FX_T2" "$WORK/in6"
check "1.0.01 served and 1.0.1 offered with other bytes is the same version republished, and is refused" 1 "$(order_rc zero1 zero2)"
check "and says it would be published again" 1 "$(grep -c 'would be published again with other bytes' "$WORK/order.out")"
mkdir -p "$WORK/in7/p"; fx_rpm "$WORK/in7/p" tiny 1.0.0 1.glyndor.any x86_64; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in7/p/"
build zero3 "$FX_T2" "$WORK/in7"
check "1.0.01 served and 1.0.0 offered is a step back, and is refused" 1 "$(order_rc zero1 zero3)"
check "and says so" 1 "$(grep -c 'would go from' "$WORK/order.out")"
build epoch1 "$FX_T1" "$WORK/in"
mkdir -p "$WORK/in8/p"; fx_rpm "$WORK/in8/p" tiny 0.5.0 1.glyndor.any x86_64 epoch=1; cp "$WORK/in/p/other-2.0.0-1.glyndor.any.x86_64.rpm" "$WORK/in8/p/"
build epoch2 "$FX_T2" "$WORK/in8"
check "a higher epoch with a lower version is a step forward" 0 "$(order_rc epoch1 epoch2)"
check "and the reverse is a step back" 1 "$(build epoch3 1790000300 "$WORK/in8"; build epoch4 1790000400 "$WORK/in"; order_rc epoch3 epoch4)"

# --other-key: the next state is signed with another key, so a package of the same version has other bytes and is counted
ordero() { # <served tree> <next tree> [retired file]: order with --other-key
	# shellcheck disable=SC2046 # two words each
	rs order --other-key $(state "$1") $(state "$2") ${3:+"$3"}
}
ordero_rc() { ordero "$@" > "$WORK/order.out" 2>&1; echo $?; }
other_bytes="$(order old bytes 2>&1 | grep -c 'published again with other bytes')"
check "the same version with other bytes is refused without the option, for one or more packages" 1 "$([ "$other_bytes" -ge 1 ] && echo 1 || echo 0)"
check "with --other-key the same version with other bytes is accepted" 0 "$(ordero_rc old bytes)"
check "and the count printed is the number of such packages" "same version with other bytes: $other_bytes" "$(ordero old bytes 2>/dev/null)"
check "the count is printed in one line" 1 "$(ordero old bytes 2>/dev/null | wc -l)"
check "and nothing is printed on the error output" 0 "$(ordero old bytes 2>&1 >/dev/null | wc -c)"
check "with --other-key and no package with other bytes, the count is 0" "same version with other bytes: 0" "$(ordero old same 2>/dev/null)"
check "with --other-key a version that goes back is still refused" 1 "$(build back2 1790000300 "$WORK/in"; ordero_rc newer back2)"
check "and says which package" 1 "$(grep -c 'tiny.x86_64 would go from' "$WORK/order.out")"
check "with --other-key a package dropped is still refused" 1 "$(ordero_rc old dropped)"
check "and named" 1 "$(grep -c 'other.x86_64 is served and would be dropped' "$WORK/order.out")"
check "with --other-key a package dropped and retired is accepted" 0 "$(ordero_rc old dropped "$WORK/retired.txt")"
check "with --other-key a revision that is not greater is still refused" 1 "$(ordero_rc old old)"
check "and says so" 1 "$(grep -c 'is not greater than the served' "$WORK/order.out")"
check "with --other-key an older revision is still refused" 1 "$(ordero_rc same old)"
# shellcheck disable=SC2046 # two words each
check "an option that is not --other-key is refused" 2 "$(rs order --bogus $(state old) $(state same) > /dev/null 2>&1; echo $?)"
check "--other-key with too few arguments is a usage error" 2 "$(rs order --other-key "$WORK/none" > /dev/null 2>&1; echo $?)"

# a decompression bomb is never decompressed whole
python3 -I - "$WORK/bomb" <<'PY'
import gzip, hashlib, sys, os
d = sys.argv[1]
os.makedirs(d + "/repodata")
raw = gzip.compress(b"<metadata>" + b"A" * (600 * 1024 * 1024) + b"</metadata>", 1)
h = hashlib.sha256(raw).hexdigest()
open(f"{d}/repodata/{h}-primary.xml.gz", "wb").write(raw)
open(d + "/repodata/repomd.xml", "w").write(f"""<?xml version="1.0"?>
<repomd xmlns="http://linux.duke.edu/metadata/repo"><revision>1790000100</revision>
<data type="primary"><checksum type="sha256">{h}</checksum><location href="repodata/{h}-primary.xml.gz"/></data></repomd>""")
PY
check "the size of the bomb on the disk is small" 1 "$([ "$(stat -c%s "$WORK"/bomb/repodata/*-primary.xml.gz)" -lt 3000000 ] && echo 1 || echo 0)"
b="$(ls "$WORK"/bomb/repodata/*-primary.xml.gz)"
check "a primary file that is huge once decompressed is refused" 1 "$(rs packages "$WORK/bomb/repodata/repomd.xml" "$b" > "$WORK/bomb.out" 2>&1; echo $?)"
check "and says it is too large" 1 "$(grep -c 'too large once decompressed' "$WORK/bomb.out")"
# a revision that is not made of ASCII digits
for rev in 17900001 179000010000 '١٧٩٠٠٠٠١٠٠' '1790000100x' '-1790000100' ' 1790000100'; do
	sed "s|<revision>[^<]*</revision>|<revision>$rev</revision>|" "$O/repodata/repomd.xml" > "$WORK/rev.xml"
	check "the revision '$rev' is refused" 1 "$(rs revision "$WORK/rev.xml" > /dev/null 2>&1; echo $?)"
done

check "a missing retired file is an error" 1 "$(order_rc old same "$WORK/nowhere.txt")"
check "a state that is not there is an error" 1 "$(rs order "$WORK/none" "$WORK/none" "$WORK/none" "$WORK/none" > /dev/null 2>&1; echo $?)"

echo "passed $pass, failed $fail"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
