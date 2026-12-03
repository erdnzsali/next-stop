import type { SupabaseClient } from "@supabase/supabase-js"
import type { FaceDetector } from "@mediapipe/tasks-vision"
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

export type FaceBox = {
  originX: number
  originY: number
  width: number
  height: number
}

const FACE_PAD = 0.4
const FACE_PIXEL = 14
const readyPhotos = new WeakSet<Blob>()

export function padFaceBox(
  box: FaceBox,
  imageWidth: number,
  imageHeight: number,
  pad = FACE_PAD,
): FaceBox {
  const growX = box.width * pad
  const growY = box.height * pad
  const originX = Math.max(0, Math.floor(box.originX - growX))
  const originY = Math.max(0, Math.floor(box.originY - growY))
  const right = Math.min(imageWidth, Math.ceil(box.originX + box.width + growX))
  const bottom = Math.min(imageHeight, Math.ceil(box.originY + box.height + growY))
  return {
    originX,
    originY,
    width: Math.max(1, right - originX),
    height: Math.max(1, bottom - originY),
  }
}

export function pixelateRegion(context: CanvasRenderingContext2D, box: FaceBox) {
  const { originX, originY, width, height } = box
  if (width < 2 || height < 2) return
  const smallWidth = Math.max(1, Math.round(width / FACE_PIXEL))
  const smallHeight = Math.max(1, Math.round(height / FACE_PIXEL))
  const scratch = document.createElement("canvas")
  scratch.width = smallWidth
  scratch.height = smallHeight
  const scratchContext = scratch.getContext("2d")
  if (!scratchContext) return
  scratchContext.imageSmoothingEnabled = false
  scratchContext.drawImage(context.canvas, originX, originY, width, height, 0, 0, smallWidth, smallHeight)
  context.imageSmoothingEnabled = false
  context.drawImage(scratch, 0, 0, smallWidth, smallHeight, originX, originY, width, height)
  context.imageSmoothingEnabled = true
}

let detectorPromise: Promise<FaceDetector> | null = null

function faceDetector(): Promise<FaceDetector> {
  if (!detectorPromise) {
    detectorPromise = loadFaceDetector().catch((error: unknown) => {
      detectorPromise = null
      throw error
    })
  }
  return detectorPromise
}

async function loadFaceDetector(): Promise<FaceDetector> {
  const vision = await import("@mediapipe/tasks-vision")
  const fileset = await vision.FilesetResolver.forVisionTasks("/mediapipe/wasm")
  return vision.FaceDetector.createFromOptions(fileset, {
    baseOptions: {
      modelAssetPath: "/mediapipe/blaze_face_full_range.tflite",
      delegate: "CPU",
    },
    runningMode: "IMAGE",
    minDetectionConfidence: 0.35,
  })
}

async function blurFaces(canvas: HTMLCanvasElement, context: CanvasRenderingContext2D) {
  let detector: FaceDetector
  try {
    detector = await faceDetector()
  } catch {
    throw new Error("This photo could not be checked for faces. It was not added.")
  }
  let detections: { boundingBox?: FaceBox }[]
  try {
    detections = detector.detect(canvas).detections
  } catch {
    throw new Error("This photo could not be checked for faces. It was not added.")
  }
  for (const detection of detections) {
    if (!detection.boundingBox) continue
    pixelateRegion(context, padFaceBox(detection.boundingBox, canvas.width, canvas.height))
  }
}

export async function compressPhoto(file: Blob, options?: { blur?: boolean }): Promise<Blob> {
  if (readyPhotos.has(file)) return file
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
    if (options?.blur !== false) await blurFaces(canvas, context)
    const blob = await new Promise<Blob | null>((resolve) => {
      canvas.toBlob(resolve, "image/jpeg", RULES.photoQuality)
    })
    if (!blob) throw new Error("This browser could not prepare the photo.")
    if (blob.size > 5 * 1024 * 1024) throw new Error("That photo is still too large after resizing.")
    readyPhotos.add(blob)
    return blob
  } finally {
    bitmap.close()
  }
}

export async function preparePhotoFile(file: File, options?: { blur?: boolean }): Promise<File> {
  const blob = await compressPhoto(file, options)
  const prepared = new File([blob], "report.jpg", { type: "image/jpeg" })
  readyPhotos.add(prepared)
  return prepared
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
