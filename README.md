# DA DNSSEC Sync Manager

A DirectAdmin plugin that automatically syncs DNSSEC keys to your domain registrar after every DNSSEC signing event. Supports ODR (Open Domain Registry), OXXA and Realtime Register.

---

## How it works

When DirectAdmin signs a domain zone, it fires a post-sign hook. This plugin installs a handler for that hook that:

1. Reads the ZSK and KSK key files from `/var/named/`
2. Looks up the domain owner and their reseller in DirectAdmin
3. Loads the reseller's registrar credentials (a reseller's or admin's own domains use its own credentials when it has them)
4. Picks the registrar: the one chosen for the domain on the **Domains** tab, or else the reseller's default registrar
5. Compares the local keys against what the registrar has on file
6. Updates the registrar if anything differs
7. Writes a per-domain status JSON file and sends a DA notification on success or failure

Each reseller sets up their own registrars and credentials through the plugin UI — no SSH access required after initial installation. A reseller can have credentials for several registrars at once; one of them is the default.

**Domain not at the registrar?** When the registrar reports that it does not have the domain, the sync asks the reseller's other registrars. Found at exactly one: that registrar is remembered for the domain (shown on the Domains tab as *Found by the sync*), the reseller gets a notification, and the domain is synced there, now and from then on. Found at none or at more than one: the domain gets an error status saying so. OXXA cannot be asked whether it has a domain, so the search never finds a domain at OXXA: choose OXXA for such domains on the Domains tab.

**Sync now, Find registrar.** The plugin pages run as `diradmin`, which cannot read the DNSSEC keys. The buttons on the Domains tab (and a changed registrar) therefore put a request in a queue, which a root cron job (`/etc/cron.d/da_dnssec_sync_manager`) runs every minute.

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
- Install the cron job that runs the queued syncs every minute (`/etc/cron.d/da_dnssec_sync_manager`)
- Restore the settings an earlier uninstall saved (see [Uninstalling](#uninstalling))

After installation, each reseller needs to configure their registrar credentials via the plugin UI before syncing will work.

---

## Registrar setup

### ODR (Open Domain Registry)

On the plugin's **Credentials** tab, every registrar has its own section: fill in the ones you have domains at. The first registrar you set up becomes your default registrar; change it under **Default registrar**. Removing a registrar's credentials leaves the others alone.

### ODR (Open Domain Registry)

Enter your ODR public key and private key. These are available from your ODR account.

### OXXA

Enter your OXXA API username and password. OXXA cannot be asked whether it has a domain, so the registrar search skips it: choose OXXA on the Domains tab for domains that are at OXXA but not at your default registrar.

Requires `xmllint` on the server:
```bash
apt install libxml2-utils   # Debian/Ubuntu
yum install libxml2         # CentOS/RHEL
```

### Realtime Register

Enter an API key: create one in the Realtime Register portal on your profile page, or as an admin under **Account details → Users**. The key is shown only once when it is created.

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

### Domains
Every domain and domain pointer on the server, with the reseller whose credentials it uses, its registrar and its last sync result. Per domain:
- **Registrar** — *Default* (the reseller's default registrar) or one of the registrars that reseller has credentials for. Changing it queues a sync at the new registrar.
- **Sync now** — queues a sync.
- **Find registrar** — asks every registrar with credentials (except OXXA) whether it has the domain; when exactly one does, the domain is set to that registrar and synced there.

Queued requests run within a minute; the page refreshes by itself while any are waiting. A warning appears when requests have waited for more than five minutes (cron job missing or cron not running).

### TLD Exceptions
Per-registrar list of TLDs to skip entirely — no API call is made. Used when a registrar does not support DNSSEC for a given TLD (e.g. `.care` or `.nu` at ODR). The list is empty by default; admins add entries via the UI.

### Credentials
Set up your own registrar credentials (used for the domains of the admin account and of users the admin created). Also shows which registrars each reseller has set up, and their default.

### Status
A dashboard showing the last sync result, and the registrar used, for every domain that has been processed. Statuses:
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
- **Domains** — their own domains and their users' domains: registrar per domain, last sync result, Sync now and Find registrar (as on the admin's Domains tab)
- **TLD Exceptions** — read-only view of the TLD exception list
- **Credentials** — set up their registrars (API keys/passwords) and choose their default registrar

---

## Upgrading

Go to **Admin Panel → Plugin Manager** and click **Update**. The plugin fetches the latest tarball from GitHub and runs `update.sh`, which reapplies permissions, updates the sync script and (re)installs the logrotate rule and the cron job. Existing credentials files keep working: the registrar in them becomes the reseller's default.

---

## Uninstalling

Go to **Admin Panel → Plugin Manager** and click **Uninstall**. The uninstall script:
- Saves the exclusion list, the TLD exceptions, the registrar chosen per domain and the registrar credentials to `/root/da_dnssec_sync_manager_backup/` (root-only); a later install restores them and removes the folder. Delete the folder yourself to remove them for good
- Removes the plugin files and the sync script at `/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh`
- Removes `dnssec_sign_post.sh` if this plugin created it, or otherwise only the lines the install appended to it
- Removes the logrotate rule and the cron job

---

## Data files

| File | Description |
|------|-------------|
| `data/excluded.txt` | Domain exclusion list — one entry per line |
| `data/tld_exceptions.txt` | TLD exception list — one `registrar\|tld` per line |
| `data/credentials/<user>.conf` | Per-reseller registrar credentials (chmod 600): the fields of every registrar set up, and `REGISTRAR`, the default |
| `data/domain_registrars.txt` | Registrar chosen per domain — `domain\|registrar\|set_by\|date`; `set_by` is a user, `auto` (found by the sync) or `lookup` (Find registrar) |
| `data/sync_queue.txt` | Queued requests from the Domains tab — `domain\|action\|user\|time`, action `sync` or `lookup` |
| `data/sync/<domain>.json` | Last sync status per domain, with the registrar used |

---

## Credits

Inspired by [DNSSEC_da_oxxa.sh](https://github.com/jordivn/Webs-Systems-Scripts/blob/main/DNSSEC_da_oxxa.sh) by Jordi van Nistelrooij @ Webs en Systems.

---

## License

GNU General Public License version 3 or later.
