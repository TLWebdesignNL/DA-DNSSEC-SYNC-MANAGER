# DA DNSSEC Sync Manager

A DirectAdmin plugin that automatically syncs DNSSEC keys to your domain registrar after every DNSSEC signing event. Supports ODR (Open Domain Registry), OXXA and Realtime Register.

---

## How it works

When DirectAdmin signs a domain zone, it fires a post-sign hook. This plugin installs a handler for that hook that:

1. Reads the ZSK and KSK key files from `/var/named/`
2. Looks up the domain owner and their reseller in DirectAdmin
3. Loads the reseller's registrar credentials (a reseller's or admin's own domains use its own credentials when it has them)
4. Compares the local keys against what the registrar has on file
5. Updates the registrar if anything differs
6. Writes a per-domain status JSON file and sends a DA notification on success or failure

Each reseller configures their own registrar and credentials through the plugin UI — no SSH access required after initial installation.

When the plugin is deactivated in the Plugin Manager, the hook still runs but the sync script stops at once: nothing is synced until the plugin is activated again.

---

## Requirements

- DirectAdmin with PHP CGI support
- `jq` — required for all registrars
- `curl` — required for all registrars
- `xmllint` (`libxml2-utils`) — required for OXXA only

---

## Installation

1. Go to **Admin Panel → Plugin Manager**
2. Upload `da_dnssec_sync_manager.tar.gz` or point to the download URL
3. Click **Install**

The install script will:
- Set correct ownership and permissions
- Create the `data/` directory with the required subdirectories
- Create an empty TLD exception list (admin populates it via the UI as needed)
- Install the sync script at `/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh`
- Create or update `/usr/local/directadmin/scripts/custom/dnssec_sign_post.sh` to call the sync script
- Install a logrotate rule for the sync log (`/etc/logrotate.d/da_dnssec_sync_manager`)
- Restore the settings an earlier uninstall saved (see [Uninstalling](#uninstalling))

After installation, each reseller needs to configure their registrar credentials via the plugin UI before syncing will work.

---

## Registrar setup

### ODR (Open Domain Registry)

In the DA panel, go to **Plugin → Credentials** and select **ODR**. Enter your ODR public key and private key. These are available from your ODR account.

### OXXA

In the DA panel, go to **Plugin → Credentials** and select **OXXA**. Enter your OXXA API username and password.

Requires `xmllint` on the server:
```bash
apt install libxml2-utils   # Debian/Ubuntu
yum install libxml2         # CentOS/RHEL
```

### Realtime Register

In the DA panel, go to **Plugin → Credentials** and select **Realtime Register**. Enter an API key: create one in the Realtime Register portal on your profile page, or as an admin under **Account details → Users**. The key is shown only once when it is created.

The plugin sets the domain's DNSSEC key data (ZSK and KSK, like the other registrars) through Realtime Register's REST API v2; the keys it sends replace those Realtime Register has. Realtime Register removes DS records that match the keys it receives. Some registries process the change later: the domain then shows **Pending** on the Status page until the next sync confirms it.

Realtime Register does not accept keys for a domain whose DNS it hosts itself (a DNS zone active there); the Status page then says so. Point such a domain to your own nameservers and remove the zone at Realtime Register, or exclude it.

---

## Look

The pages use DirectAdmin's own Evolution style: `exec/base.php` loads the panel's stylesheets and its colours (light/dark mode, the reseller's skin colours) into the plugin frame, and the pages use the skin's own classes, listed in `EVO_UI` in `exec/functions.php`. Outside the Evolution skin the pages fall back to plain readable styling. A DirectAdmin update that renames classes only needs that list adjusted.

---

## Admin panel

### Domain Exceptions
Domains added here are skipped entirely by the sync script — no API call is made. Useful for domains that are intentionally not registered at the configured registrar.

Each entry supports:
- **Reason** — optional note explaining why the domain is excluded
- **Expires** — optional date after which the exclusion is automatically ignored

### TLD Exceptions
Per-registrar list of TLDs to skip entirely — no API call is made. Used when a registrar does not support DNSSEC for a given TLD (e.g. `.care` or `.nu` at ODR). The list is empty by default; admins add entries via the UI.

### Credentials
Configure your own registrar credentials (used for domains directly under the admin account). Also shows a table of which resellers have credentials configured and which registrar they use.

### Status
A dashboard showing the last sync result for every domain that has been processed. Statuses:
- **OK** — keys are in sync
- **Excluded** — domain is on the exclusion list
- **Pending** — the registrar accepted the update but the registry has not confirmed it yet (Realtime Register)
- **Error** — sync failed, with an error message

### Logs
Displays the last 2000 lines of `/var/log/da-odr-dnssec-sync.log` with a live filter. Admin-only since the log contains API tokens. The log is rotated weekly (or at 20 MB), keeping 8 old logs.

---

## Reseller panel

Resellers have access to:
- **Domain Exceptions** — manage exclusions for their own domains and those of their users only
- **TLD Exceptions** — read-only view of the TLD exception list
- **Credentials** — configure their own registrar credentials (registrar, API keys/passwords)

---

## Upgrading

Go to **Admin Panel → Plugin Manager** and click **Update**. The plugin fetches the latest tarball from GitHub and runs `update.sh`, which reapplies permissions and updates the sync script.

---

## Uninstalling

Go to **Admin Panel → Plugin Manager** and click **Uninstall**. The uninstall script:
- Saves the exclusion list, the TLD exceptions and the registrar credentials to `/root/da_dnssec_sync_manager_backup/` (root-only); a later install restores them and removes the folder. Delete the folder yourself to remove them for good
- Removes the plugin files and the sync script at `/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh`
- Removes `dnssec_sign_post.sh` if this plugin created it, or otherwise only the lines the install appended to it
- Removes the logrotate rule

---

## Data files

| File | Description |
|------|-------------|
| `data/excluded.txt` | Domain exclusion list — one entry per line |
| `data/tld_exceptions.txt` | TLD exception list — one `registrar\|tld` per line |
| `data/credentials/<user>.conf` | Per-reseller registrar credentials (chmod 600) |
| `data/sync/<domain>.json` | Last sync status per domain |

---

## Credits

Inspired by [DNSSEC_da_oxxa.sh](https://github.com/jordivn/Webs-Systems-Scripts/blob/main/DNSSEC_da_oxxa.sh) by Jordi van Nistelrooij @ Webs en Systems.

---

## License

GNU General Public License version 3 or later.
