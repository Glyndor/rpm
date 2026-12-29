# rpm

[![CI](https://github.com/Glyndor/rpm/actions/workflows/tests.yml/badge.svg)](https://github.com/Glyndor/rpm/actions/workflows/tests.yml)

The RPM package repository of Glyndor, served at `https://rpm.glyndor.net`. It carries signed packages for
Fedora, the RHEL family, Amazon Linux and openSUSE, for `x86_64` and `aarch64`. Today it serves `podman`,
`podup` and `epistle`. `helmly-agent`, `helmly` and `epistle-panel` are not published yet.

## Install

Take `podup` as the example. `podman` and `epistle` work the same way: put their names in the address.

```sh
curl -fsSL https://rpm.glyndor.net/install/podup | sudo sh
```

The script checks the key against the fingerprint below before it imports anything, writes the repository
file with signature checks on, and installs `podup` with the system's package manager (`dnf` or `zypper`).
Nothing in it runs a downloaded package.

If you want to read it first:

```sh
curl -fsSL https://rpm.glyndor.net/install/podup -o install-podup.sh
less install-podup.sh
sudo sh install-podup.sh
```

## Supported systems

I ran the one-line install in a throwaway container of each system below, on `x86_64`, and checked that
`podup --version` printed the version the Glyndor repository offers. If the distribution already ships a
package with the same name (for example `podman`), the installer replaces it with the Glyndor one and
stops with an error if the installed version is not the repository's.

| System               | Repository id | Tested |
|----------------------|---------------|--------|
| Fedora 44            | `fc44`        | yes    |
| Fedora 45            | `fc45`        | yes    |
| AlmaLinux 9          | `el9`         | yes    |
| AlmaLinux 10         | `el10`        | yes    |
| Rocky Linux 9        | `el9`         | yes    |
| CentOS Stream 9      | `el9`         | yes    |
| CentOS Stream 10     | `el10`        | yes    |
| Oracle Linux 9       | `el9`         | yes    |
| Amazon Linux 2023    | `amzn2023`    | yes    |
| openSUSE Leap 16.1   | `leap16.1`    | yes    |
| openSUSE Tumbleweed  | `tumbleweed`  | yes    |
| RHEL 9 and 10        | `el9`, `el10` | no     |

The installer maps RHEL 9 and 10 to the same repositories as the rows above, but I have not tested them.
The packages are also built for `aarch64`, but I have not tested anything on ARM. An unlisted system stops
the installer before it changes anything.

## Manual install

The installer does these steps, and you can run them yourself. Use the repository id from the table in
place of `fc44` in the commands below. You need `gpg` on the system; it is the `gnupg2` package on Fedora
and the `gpg2` package on openSUSE.

### Fedora, the RHEL family and Amazon Linux

1. Download the key and compare its fingerprint with the one in [Signing key](#signing-key):

   ```sh
   curl -fsSL https://rpm.glyndor.net/glyndor-rpm-key.asc -o glyndor-rpm-key.asc
   gpg --show-keys --with-fingerprint glyndor-rpm-key.asc
   ```

2. Put the key in place and import it:

   ```sh
   sudo install -D -m 644 glyndor-rpm-key.asc /etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor
   sudo rpm --import /etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor
   ```

3. Write the repository file. It points its key at the file from step 2, not at a URL:

   ```sh
   curl -fsSL https://rpm.glyndor.net/fc44/glyndor.repo -o glyndor.repo
   { grep -v '^gpgkey=' glyndor.repo; echo 'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor'; } \
     | sudo tee /etc/yum.repos.d/glyndor.repo > /dev/null
   ```

4. Install:

   ```sh
   sudo dnf -y install podup
   ```

### openSUSE

Do steps 1 and 2 above. Then write the repository file under `/etc/zypp/repos.d`, with `leap16.1` or
`tumbleweed` in place of `fc44`:

```sh
curl -fsSL https://rpm.glyndor.net/leap16.1/glyndor.repo -o glyndor.repo
{ grep -v '^gpgkey=' glyndor.repo; echo 'gpgkey=file:///etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor'; } \
  | sudo tee /etc/zypp/repos.d/glyndor.repo > /dev/null
sudo zypper refresh glyndor
sudo zypper install podup
```

Do not pass `--gpg-auto-import-keys` to zypper. The key is already imported by its fingerprint in step 2,
so zypper has nothing to import.

## Update

```sh
sudo dnf upgrade --refresh podup podman epistle
```

On openSUSE:

```sh
sudo zypper refresh glyndor
sudo zypper update podup podman epistle
```

## Remove

On Fedora, the RHEL family and Amazon Linux:

```sh
sudo dnf remove podup
sudo rm /etc/yum.repos.d/glyndor.repo /etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor
```

On openSUSE:

```sh
sudo zypper remove podup
sudo rm /etc/zypp/repos.d/glyndor.repo /etc/pki/rpm-gpg/RPM-GPG-KEY-glyndor
```

Then remove the key from the RPM database. The first command shows its name:

```sh
rpm -q gpg-pubkey --qf '%{NAME}-%{VERSION}-%{RELEASE} %{SUMMARY}\n' | grep -i glyndor
sudo rpm -e gpg-pubkey-<version>-<release>   # the name the command above printed
```

Removing `podup` does not always remove Podman. On Fedora, `dnf remove podup` also removes Podman when
nothing else needs it, because `podup` pulled it in. On openSUSE, zypper keeps it. Check with `rpm -q podman`
and remove it yourself if you do not need it.

## Signing key

The packages and the repository metadata are signed with an OpenPGP Ed25519 key that belongs to this
channel alone. Its public half is `keyring/glyndor-rpm-key.asc`, and its fingerprint is:

```text
EFB7 86FD 546F 1A15 0BC0 DB86 8449 E54C 746C 11D5
```

Check a key you are handed against this fingerprint before you trust it. The
repository tests fail if the key in `keyring/` is not the one written here.

## Contributing

The guide is in [CONTRIBUTING.md](CONTRIBUTING.md). Pull requests are invitation-only;
issues are open to everyone.

## License

[MIT](LICENSE)
