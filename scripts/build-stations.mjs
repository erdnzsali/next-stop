import { readFileSync, writeFileSync } from "node:fs"
import { dirname, resolve } from "node:path"
import { fileURLToPath } from "node:url"

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..")
const source = JSON.parse(readFileSync(resolve(root, "node_modules/db-stations/data.json"), "utf8"))

const legacy = [
  ["berlin-hbf", "8011160", "Berlin Hauptbahnhof"],
  ["berlin-ost", "8010255", "Berlin Ostbahnhof"],
  ["berlin-suedkreuz", "8011113", "Berlin Südkreuz"],
  ["berlin-alex", "8011155", "Alexanderplatz"],
  ["berlin-zoo", "8010406", "Berlin Zoologischer Garten"],
  ["hamburg-hbf", "8002549", "Hamburg Hbf"],
  ["hamburg-altona", "8002553", "Hamburg-Altona"],
  ["muenchen-hbf", "8000261", "München Hbf"],
  ["muenchen-ost", "8000262", "München Ost"],
  ["koeln-hbf", "8000207", "Köln Hbf"],
  ["koeln-deutz", "8003368", "Köln Messe/Deutz"],
  ["frankfurt-hbf", "8000105", "Frankfurt (Main) Hbf"],
  ["frankfurt-flughafen", "8070003", "Frankfurt am Main Flughafen Fernbahnhof"],
  ["stuttgart-hbf", "8000096", "Stuttgart Hbf"],
  ["duesseldorf-hbf", "8000085", "Düsseldorf Hbf"],
  ["leipzig-hbf", "8010205", "Leipzig Hbf"],
  ["dresden-hbf", "8010085", "Dresden Hbf"],
  ["hannover-hbf", "8000152", "Hannover Hbf"],
  ["nuernberg-hbf", "8000284", "Nürnberg Hbf"],
  ["bremen-hbf", "8000050", "Bremen Hbf"],
  ["essen-hbf", "8000098", "Essen Hbf"],
  ["dortmund-hbf", "8000080", "Dortmund Hbf"],
  ["mannheim-hbf", "8000244", "Mannheim Hbf"],
  ["freiburg-hbf", "8000107", "Freiburg (Breisgau) Hbf"],
  ["erfurt-hbf", "8010101", "Erfurt Hbf"],
  ["mainz-hbf", "8000240", "Mainz Hbf"],
  ["augsburg-hbf", "8000013", "Augsburg Hbf"],
  ["aachen-hbf", "8000001", "Aachen Hbf"],
  ["potsdam-hbf", "8012666", "Potsdam Hbf"],
  ["rostock-hbf", "8010304", "Rostock Hbf"],
]

function sqlString(value) {
  return `'${String(value).replaceAll("'", "''")}'`
}

const rows = []
const byId = new Map()
for (const station of source) {
  const lat = station.location?.latitude
  const lon = station.location?.longitude
  if (typeof station.id !== "string" || !station.id) continue
  if (typeof station.name !== "string" || !station.name) continue
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) continue
  const row = {
    id: station.id,
    name: station.name.replace(/\s+/g, " ").trim(),
    city: String(station.address?.city ?? "").replace(/\s+/g, " ").trim(),
    lat,
    lon,
    code: String(station.ril100 ?? "").trim(),
    weight: Number.isFinite(station.weight) ? station.weight : 0,
  }
  if (byId.has(row.id)) throw new Error(`Duplicate station id ${row.id}`)
  byId.set(row.id, row)
  rows.push(row)
}

rows.sort((a, b) => a.id.localeCompare(b.id))

for (const [oldId, id, name] of legacy) {
  const station = byId.get(id)
  if (!station) throw new Error(`Missing dataset station ${id} for ${oldId}`)
  if (station.name !== name) throw new Error(`${id} is ${station.name}, expected ${name}`)
}

const json = `[\n${rows
  .map((row) => JSON.stringify([row.id, row.name, row.city, row.lat, row.lon, row.code, row.weight]))
  .join(",\n")}\n]\n`
writeFileSync(resolve(root, "src/stations.json"), json)

const values = rows.map(
  (row) =>
    `(${sqlString(row.id)}, ${sqlString(row.name)}, ${sqlString(row.city)}, ${sqlString(row.code)}, ${row.lat}, ${row.lon}, ${row.weight})`,
)

const inserts = []
for (let index = 0; index < values.length; index += 400) {
  inserts.push(
    `insert into public.stations (id, name, city, code, latitude, longitude, weight) values\n${values
      .slice(index, index + 400)
      .join(",\n")}\non conflict (id) do update set
  name = excluded.name,
  city = excluded.city,
  code = excluded.code,
  latitude = excluded.latitude,
  longitude = excluded.longitude,
  weight = excluded.weight;`,
  )
}

const remap = `drop table if exists station_id_map;
create temporary table station_id_map (
  old_id text primary key,
  new_id text not null
);
insert into station_id_map (old_id, new_id) values
${legacy.map(([oldId, id]) => `  (${sqlString(oldId)}, ${sqlString(id)})`).join(",\n")};

update public.reports as report
set station_id = map.new_id
from station_id_map as map
where report.station_id = map.old_id;

delete from public.unlocks as old_unlock
using station_id_map as map
where old_unlock.station_id = map.old_id
  and exists (
    select 1 from public.unlocks as kept
    where kept.user_id = old_unlock.user_id
      and kept.station_id = map.new_id
  );

update public.unlocks as unlock
set station_id = map.new_id
from station_id_map as map
where unlock.station_id = map.old_id;

delete from public.stations as station
using station_id_map as map
where station.id = map.old_id
  and not exists (select 1 from public.reports where station_id = station.id)
  and not exists (select 1 from public.unlocks where station_id = station.id);`

const block = `-- STATIONS:BEGIN
-- Generated from db-stations 5.0.2. Regenerate with npm run stations.
${inserts.join("\n\n")}

${remap}
-- STATIONS:END`

const schemaPath = resolve(root, "supabase/schema.sql")
let schema = readFileSync(schemaPath, "utf8")
const replaced = schema.replace(/-- STATIONS:BEGIN[\s\S]*?-- STATIONS:END/, block)
if (replaced === schema) throw new Error("Station markers were not found in supabase/schema.sql")
schema = replaced
for (const [oldId, id] of legacy) {
  const pattern = new RegExp(`('seed-[^']+', )'${oldId}'`, "g")
  schema = schema.replace(pattern, `$1'${id}'`)
}
writeFileSync(schemaPath, schema)

const lats = rows.map((row) => row.lat)
const lons = rows.map((row) => row.lon)
console.log(
  `Wrote ${rows.length} stations. lat ${Math.min(...lats).toFixed(3)}–${Math.max(...lats).toFixed(3)}, lon ${Math.min(...lons).toFixed(3)}–${Math.max(...lons).toFixed(3)}.`,
)
