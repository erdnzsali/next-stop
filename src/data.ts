import type { KindId, SeedReport, Station } from "./types.ts"
import rawStations from "./stations.json" with { type: "json" }

type StationRow = [string, string, string, number, number, string, number]

export const BERLIN_HBF = "8011160"
export const HAMBURG_HBF = "8002549"
export const HAMBURG_ALTONA = "8002553"

export const STATIONS: Station[] = (rawStations as StationRow[]).map((row) => ({
  id: row[0],
  name: row[1],
  city: row[2],
  lat: row[3],
  lon: row[4],
  code: row[5],
  weight: row[6],
}))

function report(
  id: string,
  stationId: string,
  author: string,
  kind: KindId,
  minutesAgo: number,
  text: string,
  extra: { line?: string; delayMin?: number; platform?: string } = {},
): SeedReport {
  return {
    id,
    stationId,
    author,
    kind,
    minutesAgo,
    text,
    line: extra.line ?? "",
    delayMin: extra.delayMin ?? null,
    platform: extra.platform ?? "",
  }
}

export const SEED: SeedReport[] = [
  report("seed-berlin-hbf-1", BERLIN_HBF, "Lina K.", "delay", 8, "Board still says +10. Conductor announced we are waiting for a late inbound set.", { line: "ICE 573", delayMin: 25, platform: "13" }),
  report("seed-berlin-hbf-2", BERLIN_HBF, "Jonas M.", "disruption", 42, "Police on the Stadtbahn. S3, S5, S7 and S9 are using the lower level only."),
  report("seed-berlin-hbf-3", BERLIN_HBF, "Mara T.", "access", 140, "The lift from Europaplatz to the upper tracks is taped off.", { platform: "11" }),
  report("seed-berlin-ost-1", "8010255", "Aylin S.", "crowded", 22, "Festival crowd on the eastbound platform. The last two doors were easier.", { line: "S3" }),
  report("seed-berlin-suedkreuz-1", "8011113", "Erik B.", "delay", 18, "Still a workable connection to the Ringbahn if you walk.", { line: "ICE 703", delayMin: 9, platform: "4" }),
  report("seed-berlin-alex-1", "8011155", "Fatima R.", "crowded", 15, "The S-Bahn platforms are packed. The next S5 is holding just outside the hall.", { line: "S5" }),
  report("seed-berlin-zoo-1", "8010406", "Leon H.", "delay", 55, "RE7 toward Wannsee is late. The S-Bahn side is running on time.", { line: "RE7", delayMin: 8 }),
  report("seed-hamburg-hbf-1", HAMBURG_HBF, "Sofia P.", "crowded", 11, "First two coaches are packed. Doors at the north end were easier.", { line: "RE1", platform: "12" }),
  report("seed-hamburg-hbf-2", HAMBURG_HBF, "Noah W.", "delay", 36, "Held south of the station. No new track on the board yet.", { line: "ICE 76", delayMin: 40 }),
  report("seed-hamburg-altona-1", HAMBURG_ALTONA, "Emre D.", "on-time", 210, "Boarding started on time, with seats in coach 8.", { line: "IC 2066", platform: "7" }),
  report("seed-muenchen-hbf-1", "8000261", "Lina K.", "platform", 14, "Railjet to Venezia moved from Gleis 20 to Gleis 12.", { line: "RJ 87", platform: "12" }),
  report("seed-muenchen-hbf-2", "8000261", "Jonas M.", "replacement", 48, "S8 toward the airport is not running. Staff are sending people to the rail replacement on Arnulfstrasse.", { line: "S8" }),
  report("seed-muenchen-ost-1", "8000262", "Mara T.", "on-time", 96, "RB to Mühldorf is sitting on time with room for bikes.", { line: "RB 58", platform: "6" }),
  report("seed-koeln-hbf-1", "8000207", "Aylin S.", "cancelled", 27, "RE5 to Emmerich was dropped. The next one shown is almost an hour out.", { line: "RE5" }),
  report("seed-koeln-hbf-2", "8000207", "Erik B.", "crowded", 72, "Platform 6 is shoulder to shoulder for the S11.", { line: "S11", platform: "6" }),
  report("seed-koeln-deutz-1", "8003368", "Fatima R.", "crowded", 33, "A hall exit just emptied onto Gleis 11.", { line: "S6", platform: "11" }),
  report("seed-frankfurt-hbf-1", "8000105", "Leon H.", "delay", 12, "ICE toward München is posted at +12 and the doors are still closed.", { line: "ICE 579", delayMin: 12, platform: "10" }),
  report("seed-frankfurt-hbf-2", "8000105", "Sofia P.", "disruption", 64, "Staff are sending people out of the B-level tunnel and up through the main hall."),
  report("seed-frankfurt-flughafen-1", "8070003", "Noah W.", "on-time", 44, "The train is on time. The slow part is the airport queue, not the platform.", { line: "ICE 872", platform: "4" }),
  report("seed-stuttgart-hbf-1", "8000096", "Emre D.", "delay", 19, "Construction between Stadtmitte and the station. The connection to the IC is tight.", { line: "S1", delayMin: 8 }),
  report("seed-duesseldorf-hbf-1", "8000085", "Lina K.", "crowded", 26, "Trade fair day. Letting the first train go was the only way to board.", { line: "RE1", platform: "16" }),
  report("seed-leipzig-hbf-1", "8010205", "Jonas M.", "quiet", 110, "Plenty of seats in coach 7 toward Dresden.", { line: "IC 2035", platform: "13" }),
  report("seed-dresden-hbf-1", "8010085", "Mara T.", "access", 75, "Escalator to Gleis 3 runs downward only. The lift by the Reisezentrum works."),
  report("seed-hannover-hbf-1", "8000152", "Aylin S.", "disruption", 31, "Signal fault toward Göttingen. Southbound ICE trains are about 20 minutes late."),
  report("seed-nuernberg-hbf-1", "8000284", "Erik B.", "delay", 95, "ICE south is holding outside the station. The board still shows the old track.", { line: "ICE 821", delayMin: 15 }),
  report("seed-bremen-hbf-1", "8000050", "Fatima R.", "delay", 52, "RE8 is late and the board has not changed the track.", { line: "RE8", delayMin: 15, platform: "7" }),
  report("seed-essen-hbf-1", "8000098", "Leon H.", "crowded", 41, "S1 to Dortmund is full by the stairs. Walk to the south end.", { line: "S1" }),
  report("seed-dortmund-hbf-1", "8000080", "Sofia P.", "cancelled", 17, "ICE 616 disappeared from the board. Staff pointed people to the IC on Gleis 16.", { line: "ICE 616", platform: "16" }),
  report("seed-mannheim-hbf-1", "8000244", "Noah W.", "platform", 23, "ICE 511 moved from Gleis 3 to Gleis 8.", { line: "ICE 511", platform: "8" }),
  report("seed-freiburg-hbf-1", "8000107", "Emre D.", "on-time", 130, "RE toward Basel is on time. Bikes are at the front.", { line: "RE7", platform: "1" }),
  report("seed-erfurt-hbf-1", "8010101", "Lina K.", "delay", 28, "Waiting on a connection from Frankfurt. No platform change.", { line: "ICE 1503", delayMin: 22 }),
  report("seed-mainz-hbf-1", "8000240", "Jonas M.", "disruption", 60, "S8 is ending here instead of Wiesbaden. The next through train is posted at 11 minutes.", { line: "S8" }),
  report("seed-augsburg-hbf-1", "8000013", "Mara T.", "quiet", 180, "Room for luggage and empty seats in the middle coach.", { line: "RB 67" }),
  report("seed-aachen-hbf-1", "8000001", "Aylin S.", "delay", 9, "Passport check on the platform is slowing boarding toward Brussels.", { line: "ICE 14", delayMin: 30 }),
  report("seed-potsdam-hbf-1", "8012666", "Erik B.", "cancelled", 48, "RE1 was cancelled. Staff are sending people out the south entrance.", { line: "RE1" }),
  report("seed-rostock-hbf-1", "8010304", "Fatima R.", "on-time", 240, "IC to Berlin is on Gleis 2 and boarding on time.", { line: "IC 2176", platform: "2" }),
]

export const SEEDED_STATION_IDS: string[] = [...new Set(SEED.map((item) => item.stationId))]
