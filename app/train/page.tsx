import { App } from "../../src/App.tsx"

export default async function Page({
  searchParams,
}: {
  searchParams: Promise<Record<string, string | string[] | undefined>>
}) {
  const params = await searchParams
  const line = params.line
  const station = params.station
  return (
    <App
      route={{
        name: "train",
        line: typeof line === "string" ? line : "",
        stationId: typeof station === "string" ? station : "",
      }}
    />
  )
}
