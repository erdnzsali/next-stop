import { App } from "../../src/App.tsx"

export default async function Page({
  searchParams,
}: {
  searchParams: Promise<Record<string, string | string[] | undefined>>
}) {
  const params = await searchParams
  const to = params.to
  return <App route={{ name: "messages", to: typeof to === "string" ? to : "" }} />
}
