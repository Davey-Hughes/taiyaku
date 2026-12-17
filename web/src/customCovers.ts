/**
 * Custom cover upload and reset client (`PUT`/`DELETE` `/api/library/.../cover`).
 * Knows HTTP and the 16 MiB client-side size limit; knows nothing about
 * screens or views.
 */
import { request } from './api'
import { reasonOf } from './message'

/** Server upload ceiling (`DefaultBodyLimit` in `crates/taiyaku-serve`). */
export const MAX_CUSTOM_COVER_BYTES = 16 * 1024 * 1024

/** Raster formats accepted by `cover::validate_custom_cover`. */
export const CUSTOM_COVER_ACCEPT =
  'image/jpeg,image/png,image/webp,image/gif,image/avif,image/jxl,.jxl'

export interface CustomCoverResult {
  cover: string | null
  custom_cover: boolean
}

const seriesCoverPath = (id: number) => `/api/library/series/${id}/cover`
const workCoverPath = (slug: string) =>
  `/api/library/works/${encodeURIComponent(slug)}/cover`
const editionCoverPath = (slug: string, edition: string) =>
  `/api/library/works/${encodeURIComponent(slug)}/${encodeURIComponent(edition)}/cover`

async function readCoverResult(
  path: string,
  res: Response,
): Promise<CustomCoverResult> {
  if (!res.ok) {
    const body = await res.text()
    throw new Error(reasonOf(new Error(`${path}: ${res.status} ${body}`)))
  }
  return (await res.json()) as CustomCoverResult
}

async function putCover(path: string, file: File): Promise<CustomCoverResult> {
  if (file.size > MAX_CUSTOM_COVER_BYTES) {
    throw new Error('Cover image exceeds the 16 MiB limit.')
  }
  const res = await request(path, {
    method: 'PUT',
    headers: {
      'Content-Type': file.type || 'application/octet-stream',
    },
    body: file,
  })
  return readCoverResult(path, res)
}

async function deleteCover(path: string): Promise<CustomCoverResult> {
  const res = await request(path, { method: 'DELETE' })
  return readCoverResult(path, res)
}

export const uploadSeriesCover = (
  id: number,
  file: File,
): Promise<CustomCoverResult> => putCover(seriesCoverPath(id), file)

export const deleteSeriesCover = (id: number): Promise<CustomCoverResult> =>
  deleteCover(seriesCoverPath(id))

export const uploadWorkCover = (
  slug: string,
  file: File,
): Promise<CustomCoverResult> => putCover(workCoverPath(slug), file)

export const deleteWorkCover = (slug: string): Promise<CustomCoverResult> =>
  deleteCover(workCoverPath(slug))

export const uploadEditionCover = (
  slug: string,
  edition: string,
  file: File,
): Promise<CustomCoverResult> => putCover(editionCoverPath(slug, edition), file)

export const deleteEditionCover = (
  slug: string,
  edition: string,
): Promise<CustomCoverResult> => deleteCover(editionCoverPath(slug, edition))
