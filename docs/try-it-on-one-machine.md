# Try it on one machine

The whole stack (Gitea, NetBox, both runners, the backup roles) fits on one Ubuntu 24.04 host: a VM, or a WSL2
distro on Windows. This is how the kit itself was tested end to end against a lab Arista vEOS switch. Use test
values only; nothing here is meant to stay.

You need: Ubuntu 24.04 with systemd, 4 CPU / 8 GB, internet access, and one EOS switch (vEOS is fine) that
the host can reach on port 22, with a local account and password.

## 1. A throwaway host

On Windows (WSL 2.x):

```bash
wsl --install Ubuntu-24.04 --name iac-kit-test
```

Inside it, make sure `/etc/wsl.conf` has `[boot]` `systemd=true` (then `wsl --terminate iac-kit-test` and start
it again). Work as root (`sudo -i`). Copy the kit to `/root/iac-kit` with normal Linux permissions (`cp -r`, then
`chmod -R go-w`; Ansible ignores a world-writable `ansible.cfg`).

## 2. config.env for one host

```bash
cp config.env.example config.env
```

Set `GITEA_HOST=localhost`, `NETBOX_HOST=localhost`, `NETBOX_URL=http://localhost:8000`, your switch's NTP
servers exactly as `show running-config section ntp` prints them, its management VRF, the switch account in
`DEVICE_USER`, and a mail server you can read (a local [Mailpit](https://github.com/axllent/mailpit) is ideal).

## 3. Reaching a switch behind jump hosts

If the switch sits behind one or more SSH jump hosts, route its management subnet through them with
[sshuttle](https://github.com/sshuttle/sshuttle). Ansible's `network_cli` cannot use SSH jump hosts itself, but
it does not need to when the route is transparent:

```bash
apt install -y sshuttle
sshuttle -r user@last-jump-host 192.0.2.0/24 -e "ssh -J user@first-jump-host" --daemon
```

The switch sees the login coming from the last jump host, so its ACL must allow that address.

## 4. Run the kit

Follow [install.md](install.md) steps 2 to 7 on this one host, with these differences:

| Step | On one host |
|---|---|
| 2 Gitea | Sign in once and change the admin password **before** creating the admin token for step 6 (until then the API answers 403). |
| 3 NetBox | Run `20-netbox.sh` in a real terminal: `createsuperuser` asks for the password. |
| 4 Runners | Registration tokens without the web UI: `docker exec -u git gitea gitea actions generate-runner-token` |
| 11 Backups | All roles on this host: `collector`, `source-gitea`, `source-netbox`, `collector` again. Both sources share one `iacbackup` account; each key still reads only its own folder. |

Then, as in the install guide: drift by hand (GREEN when the intent matches the switch), re-run CI, a canary
pull request, `deploy` with `limit` = the switch, `rollback_to=previous`, and a removal with and without
`allow_removals`.

## 5. Clean up

```bash
wsl --unregister iac-kit-test
```

That removes the distro with everything in it, including the encrypted test secret and the vault key.
