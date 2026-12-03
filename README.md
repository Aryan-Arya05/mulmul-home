# Mulmul Home

The main page after sign-in, at https://home.mulmul.co/.

- **Overview**: every app's headline number, sales for the last 7 days, ad alerts, low stock and, for founders and
  admins, team and task numbers from Threads and app usage.
- **Dashboards**: a tile for each app the signed-in person can open.
- **People**: directory and teams.
- **Admin** (founders and admins): people and access, teams, settings and the audit log.

Single static page (`index.html`), hosted on GitHub Pages. Sign-in uses the Mulmul Threads account. The page reads
through the same calls the apps themselves make, and People and Admin write under the same Threads database rules,
so nobody can see or change anything here that their account could not already see or change.
The Sales numbers come through the Sales gateway, which only answers approved web addresses.
