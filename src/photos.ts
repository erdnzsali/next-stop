import type { SupabaseClient } from "@supabase/supabase-js"
import { RULES } from "./logic.ts"
import type { PresentedReport } from "./types.ts"

export const PHOTO_BUCKET = "report-photos"
const SIGN_SECONDS = 35 * 60
const PHOTO_TYPES = new Set(["image/jpeg", "image/png", "image/webp", "image/gif"])
const PHOTO_PATH = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\/[0-3]\.jpg$/i

export function photoFileError(file: File): string | null {
  if (!PHOTO_TYPES.has(file.type)) return "Use a JPEG, PNG, WebP, or GIF."
  if (file.size > RULES.maxPhotoBytes) return "Each photo needs to be under 12 MB."
  return null
}

export function photoPaths(value: unknown): string[] {
  if (!Array.isArray(value)) return []
  return value.filter((item): item is string => typeof item === "string" && PHOTO_PATH.test(item)).slice(0, RULES.maxPhotos)
}

export function reportPhotoPath(userId: string, reportId: string, index: number): string {
  return `${userId}/${reportId}/${index}.jpg`
}

export async function compressPhoto(file: File): Promise<Blob> {
  const bitmap = await createImageBitmap(file, { imageOrientation: "from-image" })
  try {
    const scale = Math.min(1, RULES.photoEdge / Math.max(bitmap.width, bitmap.height))
    const width = Math.max(1, Math.round(bitmap.width * scale))
    const height = Math.max(1, Math.round(bitmap.height * scale))
    const canvas = document.createElement("canvas")
    canvas.width = width
    canvas.height = height
    const context = canvas.getContext("2d")
    if (!context) throw new Error("This browser could not prepare the photo.")
    context.fillStyle = "#ffffff"
    context.fillRect(0, 0, width, height)
    context.drawImage(bitmap, 0, 0, width, height)
    const blob = await new Promise<Blob | null>((resolve) => {
      canvas.toBlob(resolve, "image/jpeg", RULES.photoQuality)
    })
    if (!blob) throw new Error("This browser could not prepare the photo.")
    if (blob.size > 5 * 1024 * 1024) throw new Error("That photo is still too large after resizing.")
    return blob
  } finally {
    bitmap.close()
  }
}

export async function signReportPhotos(
  supabase: SupabaseClient,
  feed: PresentedReport[],
): Promise<PresentedReport[]> {
  const paths = [...new Set(feed.flatMap((report) => report.photos))]
  if (paths.length === 0) return feed
  const urls = new Map<string, string>()
  for (let start = 0; start < paths.length; start += 100) {
    const chunk = paths.slice(start, start + 100)
    const signed = await supabase.storage.from(PHOTO_BUCKET).createSignedUrls(chunk, SIGN_SECONDS)
    if (signed.error || !signed.data) continue
    for (const item of signed.data) {
      if (item.path && item.signedUrl) urls.set(item.path, item.signedUrl)
    }
  }
  return feed.map((report) => ({
    ...report,
    photoUrls: report.photos.flatMap((path) => {
      const url = urls.get(path)
      return url ? [url] : []
    }),
  }))
}
