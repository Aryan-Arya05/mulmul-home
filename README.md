# Mulmul Home

One landing page after sign-in. It shows a tile for each Mulmul app the signed-in person can open
(Threads, Ads Control, Sales & Replenishment, Production, Attendance, Stock Lookup) with one headline number each.

- Single static page (`index.html`), hosted on GitHub Pages.
- Sign-in uses the Mulmul Threads account. The page only reads data, through the same calls the apps themselves make,
  so nobody sees a number here that their account could not already see inside the app.
- The Sales number comes through the Sales gateway, which only answers approved web addresses.
