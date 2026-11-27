import { App } from "../../src/App.tsx"

export default async function Page({
  searchParams,
}: {
  searchParams: Promise<Record<string, string | string[] | undefined>>
}) {
  const params = await searchParams
  const station = params.station
  const stationId = typeof station === "string" ? station : ""
  return <App route={{ name: "post", stationId }} />
}
