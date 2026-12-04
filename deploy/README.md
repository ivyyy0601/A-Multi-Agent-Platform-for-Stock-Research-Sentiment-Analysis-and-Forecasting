# Server config (copies)

These files mirror what is installed on the production server. They are
reference copies — editing them here does not change the server.

| File | Installed at | Apply with |
|---|---|---|
| `crontab.txt` | root's crontab | `crontab deploy/crontab.txt` |
| `nginx-ivytrader.conf` | `/etc/nginx/sites-available/ivytrader` | copy, fill in `<ADANOS_API_KEY>`, then `nginx -t && systemctl reload nginx` |

Notes:
- Cron times are **UTC**; this server's cron ignores `CRON_TZ`.
- nginx blocks `/api/v1/system/` (it returns every API key unmasked while admin
  auth is off) and rate-limits endpoints that spend Claude/Gemini or adanos quota.
