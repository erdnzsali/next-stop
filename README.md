# Next Stop

A board for trains in Germany. Travelers post what they see at a station and earn points. Those points open recent reports at that station for six hours.

Reports are shared through Supabase. Points, unlocks, and your name stay with an anonymous session in this browser. There is no live departure feed. The notes shipped with the database are samples.

## Supabase

1. In Supabase, open the SQL editor and run `supabase/schema.sql`.
2. Turn on anonymous sign-ins: Authentication → Providers → Anonymous.
3. Copy the project URL and the anon key. In Vercel, add them as Config variables, not Secrets:

```
VITE_SUPABASE_URL
VITE_SUPABASE_ANON_KEY
```

Redeploy after saving them. Vite reads those values at build time. For a local copy, put the same lines in `.env`.

## Run

```bash
npm install
npm run dev
```

## Check

```bash
npm test
npm run test:browser
```
