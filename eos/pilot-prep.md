# EOS switch preparation (per pilot switch)

What a switch needs before the pipeline may log in to it. Do this by hand, on the console or your normal
change process, **before** `scripts/45-host-keys.sh`. The pipeline never changes any of these lines: it owns
`ntp server` lines only.

## 1. Things to collect first

| What | Example | Used by |
|---|---|---|
| EOS release (`show version`) | 4.3x.yF | the checks in section 5 |
| Management VRF (`show vrf`) | `MGMT` or `default` | `EOS_MGMT_VRF` in config.env |
| Current `ntp server` lines (`show running-config section ntp`) | `ntp server vrf MGMT 10.1.1.1 iburst` | the first intent: `NTP_SERVERS`, `NTP_SERVER_OPTIONS` |
| Deploy runner IP | 10.20.30.41 | the SSH ACL |
| How your switches authenticate logins today | local accounts, TACACS+, RADIUS, LDAP | section 2 |

**The first intent must equal what the switches have today.** Put exactly the `ntp server` lines the
switches already show into `NTP_SERVERS` / `NTP_SERVER_OPTIONS` (same order, same options). Then the first
drift run is GREEN and the first change is a small, reviewed PR. If the switches disagree with each other,
fix that by hand first, or pick the target and expect the first deploy to change the others.

## 2. The pipeline's account

The pipeline needs one thing from a switch: **an SSH login with a username and password that lands at
privilege 15** (or reaches it with `enable` and the same password). How the switch checks that password is
your site's choice and is configured on the switch, not in this kit. Nothing in the repositories changes.

| Your switches use | The pipeline's account | Notes |
|---|---|---|
| **Local accounts** (tested) | a local user on each switch, same password everywhere | simplest; rotation means changing it on every switch |
| TACACS+ or RADIUS | a user on the TACACS+/RADIUS server (or behind it, in AD) | keep a local fallback for when the servers are unreachable |
| LDAP / AD | a directory user in the group allowed on switches | same; see the example in section 3 |

Whatever the method:

- Name it for the pipeline only (`svc-iac-pipeline` in the examples, the `DEVICE_USER` in config.env). People
  keep their own accounts, so every change in the switch logs is attributable.
- Long random password, kept in the team password safe. `scripts/70-device-secret.sh` asks for it and stores it
  only encrypted.
- **With a central server (TACACS+, RADIUS, LDAP): lockout.** Drift logs in to every switch every 30 minutes.
  With a wrong password every switch fails at once, and a lockout policy locks the account within one run.
  Exempt this account from lockout (or set a high threshold), and follow the rotation order in
  `docs/install.md`. Password expiry: "never expires" with a scheduled rotation, or an expiry in the team
  calendar; an expired password makes every drift run red.

Local account, on each switch:

```
username svc-iac-pipeline privilege 15 role network-admin secret <PASSWORD>
```

Keep a break-glass account for people (password only in the safe) whatever the method, and never give it to
the pipeline.

## 3. Example: AD over LDAP, with local fallback (optional)

> Only if your switches authenticate against AD over LDAP. **Not tested** (the test switch used a local
> account): written from Arista's documentation. Check each command with `?` on your EOS release first.

The intent: logins are checked against AD over LDAPS through the management VRF; if **no** domain controller
answers, the switch falls back to its local accounts (a wrong AD password is a rejection, not a fallback).

```
! Trust the company CA that signed the domain controllers' LDAPS certificates
!   copy the CA certificate to the switch first, e.g. copy scp:... certificate:corp-ca.crt
management security
   ssl profile LDAPS
      trust certificate corp-ca.crt
!
ldap
   server defaults
      base-dn "DC=corp,DC=example,DC=com"
      rdn attribute user sAMAccountName
      search username svc-ldap-bind password 0 <bind-password>
      ssl-profile LDAPS
   server host dc01.corp.example.com vrf MGMT port 636
   server host dc02.corp.example.com vrf MGMT port 636
   group policy NETOPS
      search filter objectclass group attribute member
      group "CN=GG-Network-Admins,OU=Groups,DC=corp,DC=example,DC=com" role network-admin privilege 15
!
aaa group server ldap AD
   server dc01.corp.example.com vrf MGMT
   server dc02.corp.example.com vrf MGMT
!
aaa authentication login default group AD local
aaa authorization exec default group AD local
aaa authentication enable default group AD local
!
username breakglass privilege 15 role network-admin secret sha512 <hash>
```

- `svc-ldap-bind` is a separate, read-only directory account for the search (many AD setups forbid anonymous
  search). Its password is on the switch, so give it no other rights.
- `enable`: the pipeline runs `enable` after login (Ansible `become`) with the same password. If the account
  lands at privilege 15, `enable` needs no password. Test both in section 5.
- The firewall needs switches → domain controllers tcp/636.

## 4. SSH and the management ACL

```
management ssh
   vrf MGMT
      no shutdown
   ip access-group SSH-MGMT vrf MGMT in
!
ip access-list standard SSH-MGMT
   10 permit host 10.20.30.41          ! deploy runner
   20 permit 10.20.40.0/24             ! engineers' jump hosts
```

Keep your existing management ACL and add the deploy runner to it. Only the deploy runner logs in to switches;
the CI runner, Gitea and NetBox never do.

## 5. Checks before the switch is tagged `iac-managed`

From the **deploy runner VM**, as yourself (not as act-deploy):

```
ssh svc-iac-pipeline@<switch-ip>
show privilege                               ! expect 15 (or run: enable, with the same password)
configure session iac-precheck
ntp server 192.0.2.1                         ! a documentation address, harmless
commit timer 00:02:00
show running-config section ntp              ! the test line is there
! wait 2 minutes, without confirming
show running-config section ntp              ! the test line is gone again: the switch reverted by itself
show configuration sessions                  ! no session iac-precheck left pending
exit
```

That is exactly what the pipeline does on every deploy (`configure session` + `commit timer`, confirmed only
after its checks). If `commit timer` is rejected, the release is too old for auto-revert: stop and upgrade.

Then on the console, note the SSH host key for `scripts/45-host-keys.sh`:

```
show management ssh hostkey ed25519 public
```

Last: in NetBox, set the switch to platform `eos`, status active, primary IPv4 = management address, and the
tag `iac-managed`. From the next drift run on, the pipeline collects it.

## 6. Taking a switch out

Remove the tag `iac-managed` in NetBox. The next run no longer touches it. Its lines in `iac-backups` stay as
history.
