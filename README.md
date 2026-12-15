# DA DNSSEC Sync Manager

A DirectAdmin plugin that automatically syncs DNSSEC keys to your domain registrar after every DNSSEC signing event, and can turn DNSSEC on for domains: one at a time, all at once, or by itself for every new domain. Supports ODR (Open Domain Registry), OXXA and Realtime Register.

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

**Turning DNSSEC on.** The Domains tab shows per domain whether DNSSEC is on. **Turn on DNSSEC** (per domain, or for all domains without it at once) has DirectAdmin generate the keys and sign the zone, exactly as the Generate Keys and Sign buttons under DNS Administration do: through DirectAdmin's API (`CMD_API_DNS_ADMIN`, as the admin, with a short-lived login key from `da api-url`), so DirectAdmin also points `named.conf` at the signed zone. The plugin then has DirectAdmin reload named and waits until every nameserver of the domain serves the signed zone: named here (`rndc zonestatus`) and each server in the domain's NS records (same SOA serial and DNSKEY records, checked with `dig`; on a Multi-Server Setup DirectAdmin sends the signed zone to the other servers within about a minute). Only then are the keys sent to the registrar, as a DS record for keys that a nameserver does not serve would make the domain fail for validating resolvers. Before signing, the plugin checks that the domain's nameservers serve this server's zone at all: a domain whose DNS is elsewhere (Cloudflare, say) keeps DNSSEC off. **Sync now** and **Find registrar** make the same check before they send keys. From then on DirectAdmin keeps the zone signed (it re-signs on every change and monthly). Requests from the Domains tab send no notifications: the tab shows the result.

**DNSSEC for new domains.** A reseller (or the admin) can turn on *DNSSEC for new domains* on the Domains tab, and the admin can turn it on for any reseller there: every new domain and domain pointer that uses its registrar credentials then gets DNSSEC within a minute of being created, and its keys go to the registrar. The plugin installs hooks for this in DirectAdmin's hook folders (`user_create_post`, `domain_create_post`, `domain_pointer_create_post`); they only queue the domain. A new domain that does not use this server's nameservers yet, or that none of the registrars has yet (just registered, or still being transferred), is tried again every 6 hours for 7 days; only then does the usual "not found" notification go out. Domains whose DNS is not on this server, or with a TLD exception for their registrar, are left as they are.

When the plugin is deactivated in the Plugin Manager, the hook still runs but the sync script stops at once: nothing is synced until the plugin is activated again.

---

## Requirements

- DirectAdmin with PHP CGI support
- `jq` — required for all registrars
- `curl` — required for all registrars
- `xmllint` (`libxml2-utils`) — required for OXXA only
- DNSSEC enabled in DirectAdmin (`dnssec=1`; `da config-set dnssec 1`) — to turn DNSSEC on for domains
- `dig` (`bind-utils` / `bind9-dnsutils`, normally installed with BIND) — to check a domain's nameservers before its keys are sent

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
- Install the cron job that runs the queued requests every minute and notes which zones have DNSSEC (`/etc/cron.d/da_dnssec_sync_manager`)
- Install the hooks for new domains (`da_dnssec_sync_manager.sh` in `/usr/local/directadmin/scripts/custom/user_create_post/`, `domain_create_post/` and `domain_pointer_create_post/`)
- Restore the settings an earlier uninstall saved (see [Uninstalling](#uninstalling))

After installation, each reseller needs to configure their registrar credentials via the plugin UI before syncing will work.

---

## Registrar setup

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

The plugin opens on the tab you last used (remembered per browser); the panel menu's link to the plugin goes there. After an action (a save, a button on the Domains tab) or a refresh of its own, a page opens where it was scrolled to.

### Domain Exceptions
Domains added here are skipped entirely by the sync script — no API call is made. Useful for domains that are intentionally not registered at the configured registrar.

Each entry supports:
- **Reason** — optional note explaining why the domain is excluded
- **Expires** — optional date after which the exclusion is automatically ignored

### Domains
Every domain and domain pointer on the server, with the reseller whose credentials it uses, whether DNSSEC is on, its registrar and its last sync result. Per domain:
- **DNSSEC** — *On* (signed zone), *Not signed* (keys, but the zone is not signed), *Off*, or what is happening (*Turn on queued*, *Turning on…*, a new domain that is tried again). Filter the list on it with the *All domains* menu, and on reseller with the *All resellers* menu (the reseller account a domain falls under, or the admin's). The filters stay set when the page reloads after an action.
- **Registrar** — *Default* (the reseller's default registrar) or one of the registrars that reseller has credentials for. Changing it queues a sync at the new registrar (once DNSSEC is on).
- **Turn on DNSSEC** (while DNSSEC is off) — DirectAdmin generates the keys and signs the zone, then the keys go to the registrar. Not for domains without registrar credentials or on the exclusion list.
- **Sync now** — queues a sync.
- **Find registrar** — asks every registrar with credentials (except OXXA) whether it has the domain; when exactly one does, the domain is set to that registrar and synced there.

Above the list: **DNSSEC for new domains**, with a checkbox for your own account and one for each reseller (an account without registrar credentials cannot be turned on; a reseller can also change its own setting on its Domains tab), and **Turn on DNSSEC for all … domains without it**, which queues every domain the button can be used for among the domains the list shows: with a filter in use (text, DNSSEC or reseller) only those; they are done one after the other.

Queued requests run within a minute; the page refreshes by itself while any are waiting or running. A warning appears when requests have waited for more than five minutes (cron job missing or cron not running), and when DNSSEC is turned off in DirectAdmin.

### TLD Exceptions
Per-registrar list of TLDs to skip entirely — no API call is made. Used when a registrar does not support DNSSEC for a given TLD (e.g. `.care` or `.nu` at ODR). The list is empty by default; admins add entries via the UI.

### Credentials
Set up your own registrar credentials (used for the domains of the admin account and of users the admin created). Also shows which registrars each reseller has set up, their default, and whether they have DNSSEC for new domains on.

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
- **Domains** — their own domains and their users' domains: DNSSEC per domain, registrar per domain, last sync result, Turn on DNSSEC, Sync now and Find registrar, and their own setting for DNSSEC for new domains
- **TLD Exceptions** — read-only view of the TLD exception list
- **Credentials** — set up their registrars (API keys/passwords) and choose their default registrar

---

## Upgrading

Go to **Admin Panel → Plugin Manager** and click **Update**. The plugin fetches the latest tarball from GitHub and runs `update.sh`, which reapplies permissions, updates the sync script and (re)installs the logrotate rule, the cron job and the hooks for new domains. Existing credentials files keep working: the registrar in them becomes the reseller's default.

---

## Uninstalling

Go to **Admin Panel → Plugin Manager** and click **Uninstall**. The uninstall script:
- Saves the exclusion list, the TLD exceptions, the registrar chosen per domain, who has DNSSEC for new domains on, and the registrar credentials to `/root/da_dnssec_sync_manager_backup/` (root-only); a later install restores them and removes the folder. Delete the folder yourself to remove them for good
- Removes the plugin files and the sync script at `/usr/local/directadmin/scripts/custom/da-odr-dnssec-sync.sh`
- Removes `dnssec_sign_post.sh` if this plugin created it, or otherwise only the lines the install appended to it
- Removes the hooks for new domains, the logrotate rule and the cron job. DNSSEC stays on for the domains that have it: DirectAdmin keeps signing them

---

## Data files

| File | Description |
|------|-------------|
| `data/excluded.txt` | Domain exclusion list — one entry per line |
| `data/tld_exceptions.txt` | TLD exception list — one `registrar\|tld` per line |
| `data/credentials/<user>.conf` | Per-reseller registrar credentials (chmod 600): the fields of every registrar set up, and `REGISTRAR`, the default |
| `data/domain_registrars.txt` | Registrar chosen per domain — `domain\|registrar\|set_by\|date`; `set_by` is a user, `auto` (found by the sync) or `lookup` (Find registrar) |
| `data/sync_queue.txt` | Queued requests from the Domains tab and the hooks for new domains — `domain\|action\|user\|time`, action `sync`, `lookup`, `enable` (turn DNSSEC on) or `new` (a new domain) |
| `data/sync_running.txt` | What the cron job's current run still has to do (root) |
| `data/dnssec_state.txt` | Written every minute by the cron job (root): `#dnssec=1` (DNSSEC on in DirectAdmin), then `domain\|signed` or `domain\|keys` per zone with keys |
| `data/auto_dnssec.txt` | Users with DNSSEC for new domains on, one per line |
| `data/retry.txt` | New domains to try again (not on this server's nameservers yet, or at no registrar yet) — `domain\|next try\|until` (epoch seconds) |
| `data/enabling/<domain>` | Marks a domain DNSSEC is being turned on for (a few minutes), so the sign hook leaves the sync to the plugin |
| `data/sync/<domain>.json` | Last sync status per domain, with the registrar used |

---

## Credits

Inspired by [DNSSEC_da_oxxa.sh](https://github.com/jordivn/Webs-Systems-Scripts/blob/main/DNSSEC_da_oxxa.sh) by Jordi van Nistelrooij @ Webs en Systems.

---

## License

GNU General Public License version 3 or later.
