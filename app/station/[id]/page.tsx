import { App } from "../../../src/App.tsx"

export default async function Page({ params }: { params: Promise<{ id: string }> }) {
  const { id } = await params
  return <App route={{ name: "station", id: decodeURIComponent(id) }} />
}
