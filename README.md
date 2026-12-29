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

## Manufacturing (`/manufacturing/`)

A separate app served from this repo at https://home.mulmul.co/manufacturing/. It follows a fabric lot stage by stage
(fabric, dyeing, embroidery, cutting, stitching): purchase orders, job work orders and manufacturing orders, goods
received notes, vendor invoices and debit notes, each signed off by an approver, with stock kept by store.

- `manufacturing/index.html`: the whole app, one static page in the shared look.
- `manufacturing/db/001_schema.sql`: its tables and rules (`mfg_` tables in the Mulmul Threads database). Styles,
  collections and vendors are shared with Production. The rules that matter (who can approve, what locks after
  approval, the debit note raised when a final receipt is short) are enforced in the database, not only on the page.
- `manufacturing/db/002_stock.sql`: stores and the stock ledger. Approved receipts put goods into a store, an approved
  JWO or MO moves its material out to the job worker or the floor, and transfers, write-offs, counts and returns are
  recorded by hand by people with the Stock right.
- `manufacturing/db/003_stock_approval_reports.sql`: optional approval for stock changes made by hand, and saved
  reports for the report builder.
- `manufacturing/db/mfg-ask.ts`: the Supabase function behind the Ask button on that app.

Who can open it is ticked in Admin here; what each person can do is set in the app's own Settings.
`ask.js` takes an `endpoint` so an app with its own data can point the shared Ask panel at its own assistant.
